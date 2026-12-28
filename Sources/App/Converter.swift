import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct ConvertError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// User-tunable values, stored in UserDefaults and edited from the menu bar.
enum Settings {
    static var quality: Double {
        get { UserDefaults.standard.object(forKey: "quality") as? Double ?? 0.85 }
        set { UserDefaults.standard.set(newValue, forKey: "quality") }
    }
    /// 0 light, 1 balanced, 2 strong
    static var compression: Int {
        get { UserDefaults.standard.object(forKey: "compression") as? Int ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: "compression") }
    }
}

struct Outcome {
    var created: [URL] = []
    var notes: [String] = []   // soft messages, e.g. "already small"
}

enum Converter {
    static func run(_ action: Action, _ files: [URL]) -> (Outcome, [String]) {
        var out = Outcome()
        var errors: [String] = []
        func each(_ body: (URL) throws -> URL?) {
            for f in files {
                autoreleasepool {
                    do { if let u = try body(f) { out.created.append(u) } }
                    catch { errors.append("\(f.lastPathComponent): \(error.localizedDescription)") }
                }
            }
        }

        switch action {
        case .toJPEG: each { try convert($0, to: .jpeg) }
        case .toPNG: each { try convert($0, to: .png) }
        case .toHEIC: each { try convert($0, to: .heic) }
        case .toAVIF: each { try convert($0, to: UTType("public.avif")!) }
        case .toTIFF: each { try convert($0, to: .tiff) }
        case .toWebP: each { try webp($0) }
        case .resize50: each { try resize($0, factor: 0.5, notes: &out.notes) }
        case .resize25: each { try resize($0, factor: 0.25, notes: &out.notes) }
        case .resizeMax: each { try resize($0, maxSide: 2000, notes: &out.notes) }
        case .compressImage: each { try compressImage($0, notes: &out.notes) }
        case .compressPDF: each { try compressPDF($0, notes: &out.notes) }
        case .pdfToJPEG: each { try pdfToImages($0, type: .jpeg) }
        case .pdfToPNG: each { try pdfToImages($0, type: .png) }
        case .imagesToPDF:
            do { out.created.append(try imagesToPDF(files)) } catch { errors.append(error.localizedDescription) }
        case .mergePDFs:
            do { out.created.append(try mergePDFs(files)) } catch { errors.append(error.localizedDescription) }
        }
        return (out, errors)
    }

    // MARK: - Naming

    /// "photo.jpg", then "photo 2.jpg", ... Never overwrites.
    static func freeURL(_ dir: URL, _ base: String, _ ext: String) -> URL {
        let fm = FileManager.default
        func make(_ name: String) -> URL { dir.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)") }
        var url = make(base)
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = make("\(base) \(n)")
            n += 1
        }
        return url
    }

    static func output(for src: URL, suffix: String = "", ext: String) -> URL {
        let base = src.deletingPathExtension().lastPathComponent + (suffix.isEmpty ? "" : " (\(suffix))")
        return freeURL(src.deletingLastPathComponent(), base, ext)
    }

    static func ext(for type: UTType) -> String {
        type == .jpeg ? "jpg" : (type.preferredFilenameExtension ?? "img")
    }

    // MARK: - Images

    /// Tells "macOS blocked us" apart from "bad file": ImageIO and PDFKit report both as plain nil.
    static func checkReadable(_ url: URL) throws {
        do { try FileHandle(forReadingFrom: url).close() } catch {
            let e = error as NSError, posix = e.userInfo[NSUnderlyingErrorKey] as? NSError
            let reason = posix?.localizedDescription ?? e.localizedDescription
            // macOS privacy blocks give EPERM; plain file permissions give EACCES.
            let blocked = e.code == NSFileReadNoPermissionError || [Int(EPERM), Int(EACCES)].contains(posix?.code ?? 0)
            let hint = blocked ? " Allow Reshape in System Settings ▸ Privacy & Security ▸ Files & Folders." : ""
            throw ConvertError(message: "Reshape can't open this file (\(reason)).\(hint)")
        }
    }

    static func source(_ url: URL) throws -> CGImageSource {
        try checkReadable(url)
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(s) > 0 else {
            throw ConvertError(message: "Not a readable image.")
        }
        return s
    }

    /// Full image with EXIF rotation baked in, optionally scaled so its longest side is <= maxSide.
    static func oriented(_ src: CGImageSource, maxSide: Int? = nil) throws -> CGImage {
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxSide ?? max(w, h)),
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw ConvertError(message: "Could not decode image.")
        }
        return img
    }

    static func hasAlpha(_ img: CGImage) -> Bool {
        ![.none, .noneSkipFirst, .noneSkipLast].contains(img.alphaInfo)
    }

    /// JPEG has no transparency; paint transparent areas white instead of letting them go black.
    static func flattened(_ img: CGImage) -> CGImage {
        guard hasAlpha(img),
              let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return ctx.makeImage() ?? img
    }

    /// Writes one image, keeping metadata (minus orientation, which is already applied).
    static func write(_ img: CGImage, meta src: CGImageSource?, to url: URL, type: UTType, quality: Double) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw ConvertError(message: "This Mac can't write \(type.localizedDescription ?? "that format").")
        }
        var props = (src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]) ?? [:]
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        props[kCGImageDestinationLossyCompressionQuality] = quality
        let final = type == .jpeg ? flattened(img) : img
        CGImageDestinationAddImage(dest, final, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: url)
            throw ConvertError(message: "Could not save \(url.lastPathComponent).")
        }
    }

    static func convert(_ file: URL, to type: UTType, quality: Double = Settings.quality) throws -> URL {
        let src = try source(file)
        let dst = output(for: file, ext: ext(for: type))
        try write(try oriented(src), meta: src, to: dst, type: type, quality: quality)
        return dst
    }

    /// Resize and compress would keep only the first frame, so animations are refused instead of silently flattened.
    static func stillSource(_ url: URL) throws -> CGImageSource {
        let src = try source(url)
        guard CGImageSourceGetCount(src) == 1 else { throw ConvertError(message: "Animated images aren't supported yet.") }
        return src
    }

    static func resize(_ file: URL, factor: Double? = nil, maxSide: Int? = nil, notes: inout [String]) throws -> URL? {
        let src = try stillSource(file)
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let longest = max(props[kCGImagePropertyPixelWidth] as? Int ?? 0, props[kCGImagePropertyPixelHeight] as? Int ?? 0)
        let target = factor.map { max(1, Int(Double(longest) * $0)) } ?? min(longest, maxSide ?? longest)
        if factor == nil, target == longest {
            notes.append("\(file.lastPathComponent) is already \(longest) px or smaller.")
            return nil
        }
        let type = writableType(for: file)
        let label = factor.map { "\(Int($0 * 100))%" } ?? "\(target) px"
        let dst = output(for: file, suffix: label, ext: ext(for: type))
        try write(try oriented(src, maxSide: target), meta: src, to: dst, type: type, quality: Settings.quality)
        return dst
    }

    /// Same format if this Mac can write it (WebP/BMP etc. fall back to PNG or JPEG).
    static func writableType(for file: URL) -> UTType {
        guard let t = UTType(filenameExtension: file.pathExtension.lowercased()) else { return .jpeg }
        if t == .heif { return .heic }  // same format; ImageIO only saves it under the HEIC name
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        if writable.contains(t.identifier), t != .bmp { return t }
        return t == .webP ? .png : .jpeg
    }

    static func compressImage(_ file: URL, notes: inout [String]) throws -> URL? {
        let src = try stillSource(file)
        let level = Settings.compression
        let quality = [0.75, 0.6, 0.45][level]
        let maxSide: Int? = level == 2 ? 2560 : nil
        let img = try oriented(src, maxSide: maxSide)
        let t = UTType(filenameExtension: file.pathExtension.lowercased())
        // Lossy formats stay themselves; lossless ones (PNG, TIFF, BMP, WebP) become JPEG, or HEIC if transparent.
        let type: UTType
        if let t, [.jpeg, .heic, .heif].contains(t) || t.identifier == "public.avif" { type = writableType(for: file) }
        else { type = hasAlpha(img) ? .heic : .jpeg }
        let dst = output(for: file, suffix: "compressed", ext: ext(for: type))
        try write(img, meta: src, to: dst, type: type, quality: quality)
        if size(dst) >= size(file) {
            try? FileManager.default.removeItem(at: dst)
            notes.append("\(file.lastPathComponent) is already as small as it gets.")
            return nil
        }
        return dst
    }

    static func webp(_ file: URL) throws -> URL {
        let candidates = ["/opt/homebrew/bin/cwebp", "/usr/local/bin/cwebp"]
        guard let cwebp = candidates.first(where: FileManager.default.isExecutableFile) else {
            throw ConvertError(message: "WebP needs the free cwebp tool. Install it with: brew install webp")
        }
        // shortcut: WebP goes through Homebrew's cwebp because ImageIO can't write WebP; replace if Apple adds it.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = try source(file)
        try write(try oriented(src), meta: nil, to: tmp, type: .png, quality: 1)
        let dst = output(for: file, ext: "webp")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cwebp)
        p.arguments = ["-quiet", "-q", String(Int(Settings.quality * 100)), "-metadata", "none", tmp.path, "-o", dst.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ConvertError(message: "WebP conversion failed.") }
        return dst
    }

    static func size(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    static func sorted(_ files: [URL]) -> [URL] {
        files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    // MARK: - PDF

    static func imagesToPDF(_ files: [URL]) throws -> URL {
        let doc = PDFDocument()
        for f in sorted(files) {
            let img = try oriented(try source(f))
            // 300 dpi: an iPhone photo becomes a 13x10 inch page instead of 56x42. Pixels are unchanged.
            let points = NSSize(width: Double(img.width) * 72 / 300, height: Double(img.height) * 72 / 300)
            guard let page = PDFPage(image: NSImage(cgImage: img, size: points)) else {
                throw ConvertError(message: "\(f.lastPathComponent) could not be added to the PDF.")
            }
            doc.insert(page, at: doc.pageCount)
        }
        let first = sorted(files)[0]
        let dst = files.count == 1
            ? output(for: first, ext: "pdf")
            : freeURL(first.deletingLastPathComponent(), "Combined", "pdf")
        guard doc.write(to: dst) else { throw ConvertError(message: "Could not save the PDF.") }
        return dst
    }

    static func openPDF(_ file: URL) throws -> PDFDocument {
        try checkReadable(file)
        guard let doc = PDFDocument(url: file) else { throw ConvertError(message: "Not a readable PDF.") }
        guard !doc.isLocked else { throw ConvertError(message: "PDF is password protected.") }
        return doc
    }

    static func compressPDF(_ file: URL, notes: inout [String]) throws -> URL? {
        let doc = try openPDF(file)
        let dst = output(for: file, suffix: "compressed", ext: "pdf")
        // Text stays selectable; only embedded images are re-encoded and downsampled.
        guard doc.write(to: dst, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]) else {
            throw ConvertError(message: "Could not save the compressed PDF.")
        }
        if size(dst) >= size(file) {
            try? FileManager.default.removeItem(at: dst)
            notes.append("\(file.lastPathComponent) is already as small as it gets.")
            return nil
        }
        return dst
    }

    static func pdfToImages(_ file: URL, type: UTType) throws -> URL {
        let doc = try openPDF(file)
        let base = file.deletingPathExtension().lastPathComponent
        let folder = freeURL(file.deletingLastPathComponent(), "\(base) (pages)", "")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let scale = 2.0  // ~144 dpi: sharp on screen, reasonable size
        for i in 0..<doc.pageCount {
            // Free each page's bitmap right away; without this a 300-page PDF held ~1.7 GB.
            try autoreleasepool {
                guard let page = doc.page(at: i) else { return }
                let b = page.bounds(for: .mediaBox)
                let rotated = page.rotation % 180 != 0
                let size = NSSize(width: (rotated ? b.height : b.width) * scale, height: (rotated ? b.width : b.height) * scale)
                guard let cg = page.thumbnail(of: size, for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    throw ConvertError(message: "Could not render page \(i + 1).")
                }
                let name = doc.pageCount == 1 ? base : "\(base) \(i + 1)"
                try write(cg, meta: nil, to: freeURL(folder, name, ext(for: type)), type: type, quality: Settings.quality)
            }
        }
        return folder
    }

    static func mergePDFs(_ files: [URL]) throws -> URL {
        let merged = PDFDocument()
        for f in sorted(files) {
            let doc = try openPDF(f)
            for i in 0..<doc.pageCount { if let p = doc.page(at: i)?.copy() as? PDFPage { merged.insert(p, at: merged.pageCount) } }
        }
        let dst = freeURL(sorted(files)[0].deletingLastPathComponent(), "Merged", "pdf")
        guard merged.write(to: dst) else { throw ConvertError(message: "Could not save the merged PDF.") }
        return dst
    }
}
