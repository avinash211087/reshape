import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// `Reshape --selftest`: runs every action on generated files in a temp folder and checks the results.
enum SelfTest {
    static func run() -> Bool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reshape-selftest-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            print(cond ? "ok   " : "FAIL ", what)
            ok = ok && cond
        }

        // Noisy 1200x800 transparent PNG, and a 200x100 JPEG tagged "rotate 90°".
        let ctx = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for _ in 0..<4000 {
            ctx.setFillColor(CGColor(red: .random(in: 0...1), green: .random(in: 0...1), blue: .random(in: 0...1), alpha: .random(in: 0...1)))
            ctx.fill(CGRect(x: .random(in: 0...1200), y: .random(in: 0...800), width: 30, height: 30))
        }
        let png = dir.appendingPathComponent("test.png")
        let d = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(d)

        let jpg = dir.appendingPathComponent("rotated.jpg")
        let small = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let dj = CGImageDestinationCreateWithURL(jpg as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dj, small.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
        CGImageDestinationFinalize(dj)

        func pixels(_ url: URL) -> (Int, Int) {
            let p = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, nil) as! [CFString: Any]
            return (p[kCGImagePropertyPixelWidth] as! Int, p[kCGImagePropertyPixelHeight] as! Int)
        }
        func runOne(_ a: Action, _ files: [URL]) -> [URL] {
            let (out, errors) = Converter.run(a, files)
            check(errors.isEmpty, "\(a) \(errors.joined(separator: "; "))")
            return out.created
        }

        for a in [Action.toJPEG, .toHEIC, .toAVIF, .toTIFF, .toWebP] {
            let made = runOne(a, [png])
            check(made.count == 1 && Converter.size(made[0]) > 0, "\(a) wrote \(made.first?.lastPathComponent ?? "-")")
        }
        let again = runOne(.toJPEG, [png])
        check(again.first?.lastPathComponent == "test 2.jpg", "no overwrite: \(again.first?.lastPathComponent ?? "-")")

        let rotPNG = runOne(.toPNG, [jpg])
        check(rotPNG.first.map(pixels).map { $0 == (100, 200) } ?? false, "EXIF rotation applied")

        let half = runOne(.resize50, [png])
        check(half.first.map(pixels).map { $0 == (600, 400) } ?? false, "resize 50% → \(half.first?.lastPathComponent ?? "-")")
        let (capped, cappedErr) = Converter.run(.resizeMax, [png])
        check(cappedErr.isEmpty && capped.created.isEmpty && capped.notes.count == 1, "max 2000 skips smaller image with a note")

        // Two-frame GIF: resize and compress must refuse it, not flatten it.
        let gif = dir.appendingPathComponent("anim.gif")
        let dg = CGImageDestinationCreateWithURL(gif as CFURL, UTType.gif.identifier as CFString, 2, nil)!
        CGImageDestinationAddImage(dg, small.makeImage()!, nil)
        CGImageDestinationAddImage(dg, small.makeImage()!, nil)
        CGImageDestinationFinalize(dg)
        for a in [Action.resize50, .compressImage] {
            let (o, e) = Converter.run(a, [gif])
            check(o.created.isEmpty && e.count == 1, "\(a) refuses animated GIF")
        }

        // .heif can only be saved as HEIC: compress and resize must work and keep HEIC.
        let heif = dir.appendingPathComponent("photo.heif")
        try! FileManager.default.copyItem(at: dir.appendingPathComponent("test.heic"), to: heif)
        for a in [Action.compressImage, .resize50] {
            let (o, e) = Converter.run(a, [heif])
            check(e.isEmpty && (o.created.first?.pathExtension == "heic" || !o.notes.isEmpty), "\(a) on .heif: \(o.created.first?.lastPathComponent ?? o.notes.first ?? e.first ?? "-")")
        }

        // Only a permission error points to System Settings; a missing file just says so.
        let gone = Converter.run(.toPNG, [dir.appendingPathComponent("gone.jpg")]).1.first ?? ""
        check(!gone.isEmpty && !gone.contains("System Settings"), "missing file: \(gone)")
        let locked = dir.appendingPathComponent("locked.jpg")
        try! FileManager.default.copyItem(at: dir.appendingPathComponent("test.jpg"), to: locked)
        try! FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        let denied = Converter.run(.toPNG, [locked]).1.first ?? ""
        check(denied.contains("System Settings"), "unreadable file: \(denied)")
        try! FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)

        let photo = dir.appendingPathComponent("test.jpg")
        let comp = runOne(.compressImage, [photo])
        check(comp.first.map { Converter.size($0) < Converter.size(photo) } ?? false, "compress smaller: \(comp.first?.lastPathComponent ?? "-")")
        let (flat, _) = Converter.run(.compressImage, [png])
        check(flat.created.isEmpty || Converter.size(flat.created[0]) < Converter.size(png), "compress never keeps a bigger file")

        let pdf = runOne(.imagesToPDF, [png, jpg])
        check(pdf.first?.lastPathComponent == "Combined.pdf", "combine into PDF")
        let pageSize = pdf.first.flatMap { PDFDocument(url: $0)?.page(at: 0)?.bounds(for: .mediaBox).size }
        check(pageSize == CGSize(width: 24, height: 48), "PDF page at 300 dpi, rotated.jpg first: \(pageSize.map { "\($0)" } ?? "-")")
        let merged = runOne(.mergePDFs, [pdf[0], pdf[0]])
        check(merged.first.flatMap { PDFDocumentPageCount($0) } == 4, "merge 2+2 pages")
        let pages = runOne(.pdfToPNG, merged)
        let pageFiles = (try? FileManager.default.contentsOfDirectory(atPath: pages.first?.path ?? "")) ?? []
        check(pageFiles.count == 4, "PDF to PNG: \(pageFiles.count) pages in \(pages.first?.lastPathComponent ?? "-")")
        let (_, cpErrors) = Converter.run(.compressPDF, merged)
        check(cpErrors.isEmpty, "compress PDF ran")

        let link = Link.url(.toJPEG, [png])!
        check(Link.parse(link).map { $0.0 == .toJPEG && $0.1 == [png] } ?? false, "link round-trip")
        var forged = URLComponents(url: link, resolvingAgainstBaseURL: false)!
        forged.queryItems = forged.queryItems!.map { $0.name == "t" ? URLQueryItem(name: "t", value: "x") : $0 }
        check(Link.parse(forged.url!) == nil, "link without token rejected")

        print(ok ? "ALL PASSED" : "FAILURES")
        return ok
    }
}

func PDFDocumentPageCount(_ url: URL) -> Int? { PDFDocument(url: url)?.pageCount }
