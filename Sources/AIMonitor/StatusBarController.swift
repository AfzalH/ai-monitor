import AppKit
import SwiftUI
import Combine
import MonitorCore

@MainActor final class StatusBarController: NSObject, NSPopoverDelegate {
    private let store: AccountStore
    private let item: NSStatusItem
    let popover = NSPopover()
    private var settingsWindow: NSWindow?
    let settingsNavigation = SettingsNavigation()
    private var subscription: AnyCancellable?
    private var menuMonitor: MenuBarRefreshScheduler?
    private var clickMonitors: [Any] = []

    init(store: AccountStore) {
        self.store = store
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        if let button = item.button {
            button.image = MenuBarIcon.gauge
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(toggle)
            button.sendAction(on: .leftMouseDown)
            button.setAccessibilityLabel("QuotaBar for AI")
        }
        updateTitle()
        menuMonitor = MenuBarRefreshScheduler(store: store)
        subscription = store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.updateTitle() }
        }
    }
    private func updateTitle() {
        item.button?.title = store.menuLabel.isEmpty ? "" : " " + store.menuLabel
        if popover.isShown, let button = item.button {
            button.window?.contentView?.layoutSubtreeIfNeeded()
            popover.positioningRect = button.bounds
        }
    }

    @objc func toggle() {
        if popover.isShown { close(); return }
        guard let button = item.button, let screen = button.window?.screen ?? NSScreen.main else { return }
        let dashboard = DashboardView(
            screenHeight: screen.visibleFrame.height,
            settingsAction: { [weak self] in self?.openSettings() },
            reconnectAction: { [weak self] account in self?.reconnect(account) },
            heightChanged: { [weak self] height in
                Task { @MainActor in
                    guard let self, self.popover.isShown else { return }
                    self.popover.contentSize = NSSize(width: 520, height: height)
                }
            }
        ).environmentObject(store)
        let hosting = NSHostingController(rootView: dashboard)
        hosting.sizingOptions = []
        popover.contentViewController = hosting
        hosting.view.layoutSubtreeIfNeeded()
        popover.contentSize = hosting.view.fittingSize
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if popover.isShown { monitorOutsideClicks() }
        Task { await store.refresh(onOpen: true) }
    }

    private func monitorOutsideClicks() {
        // A menu bar agent can stay inactive while another app receives the click.
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.dismissIfOutside(at: NSEvent.mouseLocation)
        }) {
            clickMonitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            if let window = event.window {
                self?.dismissIfOutside(at: window.convertPoint(toScreen: event.locationInWindow))
            } else {
                self?.dismissIfOutside(at: event.locationInWindow)
            }
            return event
        }) {
            clickMonitors.append(monitor)
        }
    }

    func dismissIfOutside(at point: NSPoint) {
        guard popover.isShown, let window = popover.contentViewController?.view.window,
              !window.frame.contains(point) else { return }
        // Let the status button toggle once, without reopening after dismissal.
        if let button = item.button, let host = button.window,
           host.convertToScreen(button.convert(button.bounds, to: nil)).contains(point) { return }
        close()
    }

    func popoverDidShow(_ notification: Notification) {
        guard let window = popover.contentViewController?.view.window else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(fitPopover),
                                                   name: name, object: window)
        }
        fitPopover()
    }

    func popoverWillClose(_ notification: Notification) {
        clickMonitors.forEach { NSEvent.removeMonitor($0) }
        clickMonitors.removeAll()
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
    }

    @objc private func fitPopover() {
        // Preserve AppKit's arrow placement unless the bubble crosses a display edge.
        guard let screen = item.button?.window?.screen,
              let window = popover.contentViewController?.view.window else { return }
        let origin = PopoutPlacement.origin(frame: window.frame, screen: screen.visibleFrame)
        if origin != window.frame.origin { window.setFrameOrigin(origin) }
    }

    private func close() {
        popover.performClose(nil)
    }

    func shutdown() {
        close()
        settingsWindow?.close()
        subscription = nil
        menuMonitor?.stop()
        menuMonitor = nil
        NSStatusBar.system.removeStatusItem(item)
    }
    func reconnect(_ account: Account) {
        guard !store.demo, let current = store.accounts.first(where: { $0.id == account.id }) else { return }
        openSettings()
        settingsNavigation.reconnecting = current
    }
    private func openSettings() {
        close()
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 690),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "QuotaBar for AI Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(navigation: settingsNavigation).environmentObject(store))
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

enum PopoutPlacement {
    static func origin(frame: NSRect, screen: NSRect) -> NSPoint {
        let inset = min(8, max(0, (screen.width - frame.width) / 2))
        let x = max(screen.minX + inset, min(frame.minX, screen.maxX - inset - frame.width))
        return NSPoint(x: x, y: frame.minY)
    }
}
