import AppKit

/// Every operation Reshape offers. Raw value doubles as the NSMenuItem tag, since Finder drops representedObject.
enum Action: Int, CaseIterable {
    case toJPEG = 1, toPNG, toHEIC, toAVIF, toWebP, toTIFF
    case compressImage, resize50, resize25, resizeMax
    case imagesToPDF
    case compressPDF, pdfToJPEG, pdfToPNG, mergePDFs

    var title: String {
        switch self {
        case .toJPEG: "JPEG"
        case .toPNG: "PNG"
        case .toHEIC: "HEIC"
        case .toAVIF: "AVIF"
        case .toWebP: "WebP"
        case .toTIFF: "TIFF"
        case .compressImage: "Compress Image"
        case .resize50: "50%"
        case .resize25: "25%"
        case .resizeMax: "Max 2000 px"
        case .imagesToPDF: "Make PDF"
        case .compressPDF: "Compress PDF"
        case .pdfToJPEG: "JPEG"
        case .pdfToPNG: "PNG"
        case .mergePDFs: "Merge PDFs"
        }
    }

    /// File extensions that already are this format, so the menu can hide a pointless "convert to same".
    var sameFormatExtensions: Set<String> {
        switch self {
        case .toJPEG: ["jpg", "jpeg"]
        case .toPNG: ["png"]
        case .toHEIC: ["heic", "heif"]
        case .toAVIF: ["avif"]
        case .toWebP: ["webp"]
        case .toTIFF: ["tif", "tiff"]
        default: []
        }
    }
}

enum FileKind {
    case image, pdf, other

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff", "gif", "bmp", "avif"]

    init(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if Self.imageExtensions.contains(ext) { self = .image }
        else if ext == "pdf" { self = .pdf }
        else { self = .other }
    }
}

/// Builds the action menu for a selection. Shared by the Finder extension and the menu bar drop target.
enum ActionMenu {
    static func items(for files: [URL], target: AnyObject, action: Selector) -> [NSMenuItem] {
        let kinds = Set(files.map(FileKind.init))
        guard kinds.count == 1, let kind = kinds.first, kind != .other else { return [] }
        let exts = Set(files.map { $0.pathExtension.lowercased() })

        func item(_ a: Action, _ title: String? = nil, symbol: String? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title ?? a.title, action: action, keyEquivalent: "")
            i.tag = a.rawValue
            i.target = target
            if let symbol { i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            return i
        }
        func group(_ title: String, symbol: String, _ children: [NSMenuItem]) -> NSMenuItem {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            parent.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            let sub = NSMenu(title: title)
            children.forEach(sub.addItem)
            parent.submenu = sub
            return parent
        }

        switch kind {
        case .image:
            let formats: [Action] = [.toJPEG, .toPNG, .toHEIC, .toAVIF, .toWebP, .toTIFF]
                .filter { !exts.isSubset(of: $0.sameFormatExtensions) }
            return [
                group("Convert Image", symbol: "arrow.triangle.2.circlepath", formats.map { item($0) }),
                item(.compressImage, symbol: "arrow.down.right.and.arrow.up.left"),
                group("Resize Image", symbol: "crop", [item(.resize50), item(.resize25), item(.resizeMax)]),
                item(.imagesToPDF, files.count > 1 ? "Combine into PDF" : nil, symbol: "doc.richtext"),
            ]
        case .pdf:
            var list = [
                item(.compressPDF, symbol: "arrow.down.right.and.arrow.up.left"),
                group("PDF to Images", symbol: "photo.on.rectangle", [item(.pdfToJPEG), item(.pdfToPNG)]),
            ]
            if files.count > 1 { list.append(item(.mergePDFs, symbol: "doc.on.doc")) }
            return list
        case .other:
            return []
        }
    }
}

/// The hand-off from the sandboxed Finder extension to the app: reshape://run?t=<token>&a=<action>&f=<path>...
enum Link {
    static let scheme = "reshape"

    static func url(_ action: Action, _ files: [URL]) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "run"
        c.queryItems = [URLQueryItem(name: "t", value: reshapeToken), URLQueryItem(name: "a", value: String(action.rawValue))]
            + files.map { URLQueryItem(name: "f", value: $0.path) }
        return c.url
    }

    /// Rejects links without the build's secret token, so a web page can't trigger conversions.
    static func parse(_ url: URL) -> (Action, [URL])? {
        guard url.scheme == scheme, url.host == "run",
              let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              q.first(where: { $0.name == "t" })?.value == reshapeToken,
              let raw = q.first(where: { $0.name == "a" })?.value.flatMap(Int.init),
              let action = Action(rawValue: raw) else { return nil }
        let files = q.filter { $0.name == "f" }.compactMap(\.value).map { URL(fileURLWithPath: $0) }
        return files.isEmpty ? nil : (action, files)
    }
}
