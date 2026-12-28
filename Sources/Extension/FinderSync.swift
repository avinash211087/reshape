import Cocoa
import FinderSync

@objc(FinderSync)
final class FinderSync: FIFinderSync {
    override init() {
        super.init()
        // Watch the whole disk plus external drives so the menu shows everywhere.
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Volumes")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems,
              let files = FIFinderSyncController.default().selectedItemURLs(), !files.isEmpty else { return nil }
        let items = ActionMenu.items(for: files, target: self, action: #selector(run(_:)))
        guard !items.isEmpty else { return nil }
        let menu = NSMenu(title: "")
        items.forEach(menu.addItem)
        return menu
    }

    @objc func run(_ sender: NSMenuItem) {
        guard let action = Action(rawValue: sender.tag),
              let files = FIFinderSyncController.default().selectedItemURLs(),
              let url = Link.url(action, files) else { return }
        NSWorkspace.shared.open(url)
    }
}
