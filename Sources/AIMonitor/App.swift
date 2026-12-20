import AppKit

@MainActor final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    let store: AccountStore
    override init() {
        IdentityMigration.prepare()
        store = AccountStore()
        super.init()
    }
    private var statusBar: StatusBarController?
    func applicationWillTerminate(_ notification: Notification) { statusBar?.shutdown() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--demo") { store.showDemo() }
        statusBar = StatusBarController(store: store)
    }
}

@main @MainActor enum AIMonitorApp {
    static func main() {
        let application = NSApplication.shared
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--render-preview"), arguments.count > index + 1 {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("accounts.json")
            let store = AccountStore(file: file)
            store.showDemo()
            do { try PreviewRenderer.write(to: arguments[index + 1], store: store); exit(0) }
            catch { fputs("Preview rendering failed\n", stderr); exit(1) }
        }

        // The status item owns Settings. A SwiftUI Settings scene can open at login.
        // Keep standard editing shortcuts available in the hosted settings fields.
        let menu = NSMenu()
        let edit = NSMenu(title: "Edit")
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        application.mainMenu = menu

        let delegate = ApplicationDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
