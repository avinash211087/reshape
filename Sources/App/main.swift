import AppKit
import FinderSync
import ServiceManagement

/// Transparent layer over the menu bar button that accepts dropped files and passes clicks through.
final class DropView: NSView {
    var onDrop: ([URL]) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        autoresizingMask = [.width, .height]
    }
    required init?(coder: NSCoder) { fatalError() }

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        urls(sender).isEmpty ? [] : .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = urls(sender)
        guard !files.isEmpty else { return false }
        DispatchQueue.main.async { self.onDrop(files) }
        return true
    }
    override func mouseDown(with event: NSEvent) { superview?.mouseDown(with: event) }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var status: NSStatusItem?
    var dropped: [URL] = []
    var busy = 0 { didSet { updateIcon() } }
    /// One job at a time: two parallel jobs could both pick "photo.jpg" and one would overwrite the other.
    let work = DispatchQueue(label: "app.reshape.work", qos: .userInitiated)

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.servicesProvider = self
        if !UserDefaults.standard.bool(forKey: "hideIcon") { showIcon() }
        if !UserDefaults.standard.bool(forKey: "didFirstRun") {
            UserDefaults.standard.set(true, forKey: "didFirstRun")
            try? SMAppService.mainApp.register()
        }
    }

    // Opening Reshape again (Spotlight, Finder) brings a hidden icon back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        UserDefaults.standard.set(false, forKey: "hideIcon")
        showIcon()
        status?.button?.performClick(nil)
        return false
    }

    /// Right-click ▸ Services ▸ Reshape…: macOS hides Finder extension menus in iCloud Drive folders, Services still work there.
    @objc func reshapeFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let files = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !files.isEmpty else { return }
        DispatchQueue.main.async { self.showActionMenu(files, atMouse: true) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let (action, files) = Link.parse(url) { perform(action, files) }
        }
    }

    // MARK: - Work

    func perform(_ action: Action, _ files: [URL]) {
        busy += 1
        work.async {
            let (outcome, errors) = Converter.run(action, files)
            DispatchQueue.main.async {
                self.busy -= 1
                if !errors.isEmpty {
                    NSLog("Reshape errors: %@", errors.joined(separator: " | "))
                    self.alert("Couldn't finish", errors.joined(separator: "\n"), style: .warning)
                } else if !outcome.notes.isEmpty {
                    let title = outcome.created.isEmpty ? "Nothing to do" : "Some files were skipped"
                    self.alert(title, outcome.notes.joined(separator: "\n"), style: .informational)
                }
                if !outcome.created.isEmpty { NSSound(named: "Pop")?.play() }
            }
        }
    }

    func alert(_ title: String, _ text: String, style: NSAlert.Style) {
        NSApp.activate()
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.alertStyle = style
        a.runModal()
    }

    // MARK: - Menu bar

    func showIcon() {
        guard status == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        if let button = item.button {
            let drop = DropView(frame: button.bounds)
            drop.onDrop = { [weak self] in self?.showActionMenu($0) }
            button.addSubview(drop)
        }
        status = item
        updateIcon()
    }

    func updateIcon() {
        let name = busy > 0 ? "hourglass" : "wand.and.stars"
        status?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Reshape")
    }

    /// Same action menu as Finder's, under the menu bar icon (drop) or at the mouse pointer (Services).
    func showActionMenu(_ files: [URL], atMouse: Bool = false) {
        let button = status?.button
        guard atMouse || button != nil else { return }
        let menu = NSMenu()
        let items = ActionMenu.items(for: files, target: self, action: #selector(runDropped(_:)))
        if items.isEmpty {
            menu.addItem(withTitle: "Pick only images or only PDFs", action: nil, keyEquivalent: "")
        } else {
            let header = NSMenuItem(title: files.count == 1 ? files[0].lastPathComponent : "\(files.count) files", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            items.forEach(menu.addItem)
        }
        dropped = files
        if atMouse {
            let point = NSEvent.mouseLocation
            // A menu opened mid-activation is closed by macOS when the switch finishes, so open it once active.
            if NSApp.isActive {
                menu.popUp(positioning: nil, at: point, in: nil)
            } else {
                var token: NSObjectProtocol?
                token = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                    if let token { NotificationCenter.default.removeObserver(token) }
                    menu.popUp(positioning: nil, at: point, in: nil)
                }
                NSApp.activate()
            }
        } else if let button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 6), in: button)
        }
    }

    @objc func runDropped(_ sender: NSMenuItem) {
        guard let action = Action(rawValue: sender.tag) else { return }
        perform(action, dropped)
    }

    // Rebuilt each time it opens, so checkmarks are always current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let hint = NSMenuItem(title: "Right-click files in Finder, or drop them here", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())

        menu.addItem(choice("Convert Quality", options: ["Maximum", "High", "Balanced", "Small"],
                            selected: [1.0, 0.85, 0.7, 0.5].firstIndex(of: Settings.quality) ?? 1,
                            action: #selector(setQuality(_:))))
        menu.addItem(choice("Compression", options: ["Light", "Balanced", "Strong"],
                            selected: Settings.compression, action: #selector(setCompression(_:))))
        menu.addItem(.separator())

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        if !FIFinderSyncController.isExtensionEnabled {
            let ext = NSMenuItem(title: "Turn On Finder Menu…", action: #selector(openExtensions), keyEquivalent: "")
            ext.target = self
            menu.addItem(ext)
        }
        let hide = NSMenuItem(title: "Hide Menu Bar Icon", action: #selector(hideIcon), keyEquivalent: "")
        hide.target = self
        hide.toolTip = "Open Reshape again from Applications to bring it back."
        menu.addItem(hide)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Reshape", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    func choice(_ title: String, options: [String], selected: Int, action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (i, name) in options.enumerated() {
            let item = NSMenuItem(title: name, action: action, keyEquivalent: "")
            item.tag = i
            item.target = self
            item.state = i == selected ? .on : .off
            sub.addItem(item)
        }
        parent.submenu = sub
        return parent
    }

    @objc func setQuality(_ s: NSMenuItem) { Settings.quality = [1.0, 0.85, 0.7, 0.5][s.tag] }
    @objc func setCompression(_ s: NSMenuItem) { Settings.compression = s.tag }
    @objc func openExtensions() { FIFinderSyncController.showExtensionManagementInterface() }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { alert("Couldn't change login setting", error.localizedDescription, style: .warning) }
    }

    @objc func hideIcon() {
        UserDefaults.standard.set(true, forKey: "hideIcon")
        if let s = status { NSStatusBar.system.removeStatusItem(s) }
        status = nil
    }
}

if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run() ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
