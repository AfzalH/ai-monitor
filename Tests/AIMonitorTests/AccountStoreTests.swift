import Foundation
import Testing
import MonitorCore
@testable import AIMonitor

@MainActor private final class MemoryVault: CredentialVault {
    var values: [UUID: Credential] = [:]
    func save(_ credential: Credential, id: UUID) { values[id] = credential }
    func read(_ id: UUID) throws -> Credential {
        guard let value = values[id] else { throw MonitorError.invalidPayload }; return value
    }
    func remove(_ id: UUID) { values[id] = nil }
}
private actor DelayedTransport: UsageTransport {
    var waiting: CheckedContinuation<Void, Never>?
    var started = false
    func get(_ request: URLRequest) async throws -> Data {
        if request.url!.path.hasSuffix("rate-limit-reset-credits") { throw MonitorError.invalidPayload }
        started = true
        await withCheckedContinuation { waiting = $0 }
        return Data(#"{"rate_limit":{"primary_window":{"used_percent":99,"limit_window_seconds":18000}}}"#.utf8)
    }
    func release() { waiting?.resume(); waiting = nil }
    func resetStarted() { started = false }
}
@Test @MainActor func reconnectCannotBeOverwrittenByOldRefresh() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = DelayedTransport()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault())
    let account = Account(name: "First", provider: .codex)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "old"), snapshot: UsageSnapshot(plan: "Pro", windows: [QuotaWindow("Weekly", used: 70)]))
    let refresh = Task { await store.refresh() }
    while !(await transport.started) { await Task.yield() }
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "new"), snapshot: UsageSnapshot(plan: "Pro", windows: [QuotaWindow("Weekly", used: 3)]))
    await transport.release()
    await refresh.value
    #expect(store.snapshots[account.id]?.windows.first?.used == 3)
    #expect(store.errors[account.id] == nil)
}
@Test @MainActor func sameProviderAccountsPersistSeparatelyWithoutSecrets() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("accounts.json")
    let vault = MemoryVault()
    let store = AccountStore(file: file, vault: vault)
    let first = Account(name: "Original", provider: .codex)
    let second = Account(name: "Backup", provider: .codex)
    for account in [first, second] {
        try store.save(account: account, credential: Credential(kind: .bearer, secret: "secret-\(account.name)"), snapshot: UsageSnapshot(plan: "Pro", windows: [QuotaWindow("Weekly", used: 1)]))
    }
    let disk = try String(contentsOf: file, encoding: .utf8)
    #expect(!disk.contains("secret-"))
    let restored = AccountStore(file: file, vault: vault)
    #expect(restored.accounts.count == 2)
    restored.remove(first)
    #expect(restored.accounts == [second])
    #expect(vault.values[first.id] == nil)
    #expect(vault.values[second.id]?.secret == "secret-Backup")
}
@Test @MainActor func cancelledVerificationNeverSavesAccount() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = DelayedTransport()
    let vault = MemoryVault()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: vault)
    let account = Account(name: "Cancelled", provider: .codex)
    let operation = Task { try await store.verifyAndSave(account: account, credential: Credential(kind: .bearer, secret: "fixture")) }
    while !(await transport.started) { await Task.yield() }
    operation.cancel()
    await transport.release()
    _ = try? await operation.value
    #expect(store.accounts.isEmpty)
    #expect(vault.values.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("accounts.json").path))
}

@Test @MainActor func renamePreservesConnectionAndUsage() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("accounts.json")
    let vault = MemoryVault()
    let store = AccountStore(file: file, vault: vault)
    let account = Account(name: "Original", provider: .codex)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Pro", windows: [QuotaWindow("Weekly", used: 7)]))
    try store.rename(account, to: "  Work  ")
    #expect(store.accounts.first?.name == "Work")
    #expect(store.accounts.first?.id == account.id)
    #expect(store.snapshots[account.id]?.windows.first?.used == 7)
    #expect(vault.values[account.id]?.secret == "fixture")
    #expect(AccountStore(file: file, vault: vault).accounts.first?.name == "Work")
    #expect(throws: MonitorError.self) { try store.rename(account, to: "  ") }
}

private actor CountingTransport: UsageTransport {
    var calls = 0
    var fail = false
    func get(_ request: URLRequest) async throws -> Data {
        calls += 1
        if fail { throw MonitorError.message("Rate limited") }
        return Data(#"{"five_hour":{"utilization":5}}"#.utf8)
    }
    func setFailure() { fail = true }
}

@Test @MainActor func refreshCooldownIncludesFailuresAndManualBypassesIt() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = CountingTransport()
    var now = Date(timeIntervalSince1970: 1000)
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), now: { now })
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    await store.refresh(onOpen: true)
    now = now.addingTimeInterval(59)
    await store.refresh(onOpen: true)
    #expect(await transport.calls == 1)
    await store.refresh()
    #expect(await transport.calls == 2)
    await transport.setFailure()
    now = now.addingTimeInterval(60)
    await store.refresh(onOpen: true)
    await store.refresh(onOpen: true)
    #expect(await transport.calls == 3)
    #expect(store.errors[account.id] != nil)
}

@Test @MainActor func accountOrderingSurvivesReloadWithoutChangingCredentials() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("accounts.json")
    let vault = MemoryVault()
    let store = AccountStore(file: file, vault: vault)
    let first = Account(name: "First", provider: .claude)
    let second = Account(name: "Second", provider: .codex)
    for account in [first, second] {
        try store.save(account: account, credential: Credential(kind: .bearer, secret: account.name), snapshot: UsageSnapshot(plan: "Plan", windows: []))
    }
    try store.moveAccount(second, by: -1)
    #expect(store.accounts == [second, first])
    #expect(AccountStore(file: file, vault: vault).accounts == [second, first])
    try store.moveAccount(second, by: -1)
    #expect(store.accounts == [second, first])
    #expect(vault.values[first.id]?.secret == "First")
    #expect(vault.values[second.id]?.secret == "Second")
}

import AppKit
import SwiftUI

@Test @MainActor func popoutShrinksForOneAccountAndCapsLongLists() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), vault: MemoryVault())
    func addAccount() throws {
        try store.save(account: Account(name: "Account", provider: .claude), credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: [QuotaWindow("5 hours", used: 3), QuotaWindow("Weekly", used: 7)]))
    }
    try addAccount()
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    defaults.set(40.0, forKey: "popoverHeightPercent")
    var measured: CGFloat = 0
    let view = DashboardView(screenHeight: 1000, heightChanged: { measured = $0 }).environmentObject(store).defaultAppStorage(defaults)
    let hosting = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 520, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = hosting
    window.orderFront(nil)
    defer { window.close() }
    for _ in 0..<5 {
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(measured > 100 && measured < 400)
    for _ in 0..<5 { try addAccount() }
    for _ in 0..<5 {
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(measured == 400)
}

@Test @MainActor func nativeStatusItemOpensMeasuredPopoverAndTogglesClosed() async throws {
    _ = NSApplication.shared
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("accounts.json")
    let store = AccountStore(file: file, vault: MemoryVault())
    store.showDemo()
    let controller = StatusBarController(store: store)
    defer { controller.shutdown() }
    // Allow AppKit to attach the status button to the menu bar before anchoring.
    try await Task.sleep(for: .milliseconds(150))
    controller.toggle()
    for _ in 0..<10 { try await Task.sleep(for: .milliseconds(30)) }
    let popover = controller.popover
    #expect(popover.isShown)
    #expect(popover.behavior == .transient)
    #expect(popover.contentSize.height > 100)
    #expect(popover.contentSize.width == 520)
    let window = try #require(popover.contentViewController?.view.window)
    #expect(window.isVisible)
    let frame = window.frame
    controller.dismissIfOutside(at: NSPoint(x: frame.midX, y: frame.midY))
    #expect(popover.isShown)
    controller.dismissIfOutside(at: NSPoint(x: frame.midX, y: frame.minY - 10))
    for _ in 0..<30 where popover.isShown { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!popover.isShown)

    controller.toggle()
    try await Task.sleep(for: .milliseconds(300))
    #expect(popover.isShown)
    controller.toggle()
    for _ in 0..<30 where popover.isShown { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!popover.isShown)
}

@Test @MainActor func menuLabelUsesOnlyFirstAccountAndPreferencesPersist() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let file = dir.appendingPathComponent("accounts.json")
    let vault = MemoryVault()
    let store = AccountStore(file: file, vault: vault, defaults: defaults)
    let first = Account(name: "First", provider: .claude)
    let second = Account(name: "Second", provider: .claude)
    for (account, used) in [(first, 20.0), (second, 90.0)] {
        try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: [QuotaWindow("Weekly", used: used)]))
    }
    #expect(store.menuLabel == "80%")
    store.setMenuPrefix("", for: first)
    #expect(store.menuLabel == "80%")
    try store.moveAccount(second, by: -1)
    #expect(store.menuLabel == "80%")
    store.setMenuEnabled(first, false)
    #expect(store.menuLabel.isEmpty)
    let restored = AccountStore(file: file, vault: vault, defaults: defaults)
    #expect(!restored.isMenuEnabled(first))
    #expect(restored.menuPrefix(for: first).isEmpty)
}

@Test @MainActor func backgroundRefreshOnlyFetchesTopAccountAndStopsWhenDisabled() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = CountingTransport()
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    var now = Date(timeIntervalSince1970: 1000)
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), now: { now }, defaults: defaults)
    let first = Account(name: "First", provider: .claude)
    let second = Account(name: "Second", provider: .claude)
    for account in [first, second] {
        try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: [QuotaWindow("Weekly", used: 50)]))
    }
    await store.refreshMenuAccounts()
    #expect(await transport.calls == 1)
    #expect(store.snapshots[first.id]?.windows.first?.used == 5)
    #expect(store.snapshots[second.id]?.windows.first?.used == 50)
    await store.refresh(onOpen: true)
    #expect(await transport.calls == 2) // Opening skips the top account already fetched.
    store.setMenuEnabled(store.accounts.first!, false)
    try store.moveAccount(second, by: -1)
    now = now.addingTimeInterval(60)
    await store.refreshMenuAccounts()
    #expect(await transport.calls == 2)
}

@Test @MainActor func schedulerFollowsTopAccountAndCanBeStopped() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = CountingTransport()
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), defaults: defaults)
    let first = Account(name: "First", provider: .claude)
    let second = Account(name: "Second", provider: .claude)
    for account in [first, second] {
        try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    }
    store.setMenuEnabled(store.accounts.first!, false)
    let monitor = MenuBarRefreshScheduler(store: store, network: TestConnectivityMonitor())
    defer { monitor.stop() }
    try await Task.sleep(for: .milliseconds(80))
    #expect(await transport.calls == 0)
    store.setMenuEnabled(store.accounts.first!, true)
    for _ in 0..<50 where store.snapshots[first.id]?.windows.first?.used != 5 { try await Task.sleep(for: .milliseconds(10)) }
    let firstCalls = await transport.calls
    #expect(firstCalls == 1)
    try store.moveAccount(second, by: -1)
    store.setMenuEnabled(second, true)
    for _ in 0..<50 where store.snapshots[second.id]?.windows.first?.used != 5 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await transport.calls == 2)
    monitor.stop()
    store.setMenuEnabled(store.accounts.first!, false)
    store.setMenuEnabled(store.accounts.first!, true)
    try await Task.sleep(for: .milliseconds(80))
    #expect(await transport.calls == 2)
}

@Test @MainActor func disablingMenuMonitorCancelsPendingUpdateWithoutAccountError() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = DelayedTransport()
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), defaults: defaults)
    let account = Account(name: "Top", provider: .codex)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Pro", windows: [QuotaWindow("Weekly", used: 7)]))
    let monitor = MenuBarRefreshScheduler(store: store, network: TestConnectivityMonitor())
    defer { monitor.stop() }
    while !(await transport.started) { await Task.yield() }
    store.setMenuEnabled(store.accounts.first!, false)
    // Let the published settings change cancel the scheduler before the
    // deliberately cancellation-insensitive transport returns its response.
    try await Task.sleep(for: .milliseconds(30))
    await transport.release()
    try await Task.sleep(for: .milliseconds(30))
    #expect(store.snapshots[account.id]?.windows.first?.used == 7)
    #expect(store.errors[account.id] == nil)
    #expect(store.menuLabel.isEmpty)
}

@Test @MainActor func cancelledTopRefreshCanRetryImmediately() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = DelayedTransport()
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), defaults: defaults)
    let account = Account(name: "Top", provider: .codex)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Pro", windows: [QuotaWindow("Weekly", used: 7)]))
    let cancelled = Task { await store.refreshMenuAccounts() }
    while !(await transport.started) { await Task.yield() }
    cancelled.cancel()
    await transport.release()
    await cancelled.value
    #expect(store.nextMenuRefreshDelay == 1)
    await transport.resetStarted()
    let retry = Task { await store.refreshMenuAccounts() }
    for _ in 0..<50 where !(await transport.started) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await transport.started)
    await transport.release()
    await retry.value
    #expect(store.snapshots[account.id]?.windows.first?.used == 99)
}

@Test @MainActor func backgroundDelayTracksLastActualAttempt() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = CountingTransport()
    var now = Date(timeIntervalSince1970: 1000)
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), now: { now }, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    try store.save(account: Account(name: "Top", provider: .claude), credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    await store.refreshMenuAccounts()
    now = now.addingTimeInterval(30)
    #expect(store.nextMenuRefreshDelay == 30)
    await store.refresh()
    now = now.addingTimeInterval(30)
    await store.refreshMenuAccounts()
    #expect(await transport.calls == 2)
    #expect(store.nextMenuRefreshDelay == 30)
}

private actor ProviderMenuTransport: UsageTransport {
    var accounts: [String] = []
    func get(_ request: URLRequest) async throws -> Data {
        if request.url!.path.hasSuffix("rate-limit-reset-credits") { throw MonitorError.invalidPayload }
        accounts.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
        return Data(#"{"five_hour":{"utilization":20},"rate_limit":{"primary_window":{"used_percent":50,"limit_window_seconds":604800}}}"#.utf8)
    }
}

@Test @MainActor func accountMenuSupportsMultipleAccountsOfSameProvider() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let file = dir.appendingPathComponent("accounts.json")
    let transport = ProviderMenuTransport()
    let vault = MemoryVault()
    let store = AccountStore(file: file, client: UsageClient(transport: transport), vault: vault, defaults: defaults)
    let first = Account(name: "Codex main", provider: .codex)
    let second = Account(name: "Codex backup", provider: .codex)
    let claude = Account(name: "Claude", provider: .claude)
    for (account, used) in [(first, 20.0), (second, 50.0), (claude, 10.0)] {
        try store.save(account: account, credential: Credential(kind: .bearer, secret: account.name), snapshot: UsageSnapshot(plan: "Plan", windows: [QuotaWindow("Weekly", used: used)]))
    }
    #expect(store.menuAccounts.map(\.id) == [first.id])
    store.setMenuEnabled(second, true)
    store.setMenuPrefix("x1", for: first)
    store.setMenuPrefix("x2", for: second)
    #expect(store.menuLabel == "x1 80% · x2 50%")
    store.compactMenuQuota = true
    #expect(store.menuLabel == "x1 ∞ · x2 ∞")
    #expect(AccountStore(file: file, vault: vault, defaults: defaults).compactMenuQuota)
    try store.save(account: second, credential: Credential(kind: .bearer, secret: second.name),
                   snapshot: UsageSnapshot(plan: "Plan", windows: [QuotaWindow("Weekly", used: 51)]))
    #expect(store.menuLabel == "x1 ∞ · x2 49%")
    store.compactMenuQuota = false
    #expect(store.menuLabel == "x1 80% · x2 49%")
    await store.refreshMenuAccounts()
    #expect(await transport.accounts == ["Bearer Codex main", "Bearer Codex backup"])
    try store.moveAccount(second, by: -1)
    try store.rename(first, to: "Renamed")
    #expect(store.menuAccounts.map(\.id) == [second.id, first.id])
    let restored = AccountStore(file: file, vault: vault, defaults: defaults)
    #expect(restored.isMenuEnabled(first) && restored.isMenuEnabled(second))
    #expect(!restored.isMenuEnabled(claude))
    #expect(restored.menuPrefix(for: first) == "x1")
    #expect(restored.menuPrefix(for: second) == "x2")
    store.setMenuEnabled(first, false)
    store.setMenuEnabled(second, false)
    #expect(AccountStore(file: file, vault: vault, defaults: defaults).menuAccounts.isEmpty)
}

@Test @MainActor func providerPreferencesMigrateToPreviouslyDisplayedAccounts() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("accounts.json")
    let accounts = [Account(name: "First", provider: .codex), Account(name: "Backup", provider: .codex), Account(name: "Claude", provider: .claude)]
    try JSONEncoder().encode(accounts).write(to: file)
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    defaults.set(["codex": true, "claude": false], forKey: "menuProviderChoices")
    defaults.set(["codex": "Custom"], forKey: "menuProviderPrefixes")
    let store = AccountStore(file: file, vault: MemoryVault(), defaults: defaults)
    #expect(store.menuAccounts.map(\.id) == [accounts[0].id])
    #expect(store.menuPrefix(for: accounts[0]) == "Custom")
    store.setMenuEnabled(accounts[1], true)
    #expect(AccountStore(file: file, vault: MemoryVault(), defaults: defaults).menuAccounts.count == 2)
}

private actor RateLimitedTransport: UsageTransport {
    var calls = 0
    func get(_ request: URLRequest) async throws -> Data {
        calls += 1
        throw HTTPRateLimitError(retryAt: nil)
    }
}
@Test @MainActor func manualRefreshCannotBypassClaudeServerBackoff() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = UUID().uuidString
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let transport = RateLimitedTransport()
    let client = UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite))
    let vault = MemoryVault()
    let file = dir.appendingPathComponent("accounts.json")
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let store = AccountStore(file: file, client: client, vault: vault, defaults: defaults)
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: [QuotaWindow("Weekly", used: 20)]))
    await store.refresh()
    await store.refresh()
    await store.refreshMenuAccounts()
    #expect(await transport.calls == 1)
    #expect(store.snapshots[account.id]?.windows.first?.used == 20)
    #expect(store.errors[account.id]?.contains("Paused until") == true)
    #expect(store.nextMenuRefreshDelay > 800)
    let restored = AccountStore(file: file, client: UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite)), vault: vault, defaults: defaults)
    await restored.refresh()
    #expect(await transport.calls == 1)
}

@Test @MainActor func offlineRefreshWaitsAndRetriesAllRequestedAccountsOnConnection() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = CountingTransport()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    for name in ["First", "Second"] {
        try store.save(account: Account(name: name, provider: .claude), credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    }
    store.setNetworkAvailable(false)
    await store.refresh(onOpen: true)
    await store.refreshMenuAccounts()
    #expect(await transport.calls == 0)
    store.setNetworkAvailable(true)
    await store.refreshPendingAccounts()
    #expect(await transport.calls == 2)
    #expect(store.snapshots.values.allSatisfy { $0.windows.first?.used == 5 })
    await store.refreshPendingAccounts()
    #expect(await transport.calls == 2)
}

private actor RecoveringTransport: UsageTransport {
    var offline = true
    var calls = 0
    func get(_ request: URLRequest) async throws -> Data {
        calls += 1
        if offline { throw URLError(.notConnectedToInternet) }
        return Data(#"{"five_hour":{"utilization":8}}"#.utf8)
    }
    func connect() { offline = false }
}
@Test @MainActor func connectionFailureRetriesNonMenuAccountWithoutWaitingForOpenCooldown() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = RecoveringTransport()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Not in menu", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    store.setMenuEnabled(account, false)
    await store.refresh(onOpen: true)
    #expect(store.errors[account.id] != nil)
    await store.refreshPendingAccounts()
    #expect(await transport.calls == 1)
    await transport.connect()
    store.setNetworkAvailable(false)
    store.setNetworkAvailable(true)
    await store.refreshPendingAccounts()
    #expect(store.errors[account.id] == nil)
    #expect(store.snapshots[account.id]?.windows.first?.used == 8)
    await store.refreshPendingAccounts()
    #expect(await transport.calls == 2)
}
@Test @MainActor func reconnectDoesNotBypassProviderBackoff() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = RateLimitedTransport()
    let suite = UUID().uuidString
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite)), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    await store.refresh()
    store.setNetworkAvailable(false)
    await store.refresh()
    store.setNetworkAvailable(true)
    await store.refreshPendingAccounts()
    #expect(await transport.calls == 1)
    #expect(store.errors[account.id]?.contains("Paused until") == true)
}

@MainActor private final class TestConnectivityMonitor: ConnectivityMonitoring {
    var changed: (@Sendable (Bool) -> Void)?
    var connected = true
    func start(_ changed: @escaping @Sendable (Bool) -> Void) {
        self.changed = changed
        changed(connected)
    }
    func cancel() { changed = nil }
    func setConnected(_ connected: Bool) { self.connected = connected; changed?(connected) }
}

@Test @MainActor func schedulerWaitsForNetworkAndFetchesWhenItReturns() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = CountingTransport()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Startup", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    let network = TestConnectivityMonitor()
    network.connected = false
    let scheduler = MenuBarRefreshScheduler(store: store, network: network)
    defer { scheduler.stop() }
    await store.refresh()
    try await Task.sleep(for: .milliseconds(40))
    #expect(await transport.calls == 0)
    network.setConnected(true)
    for _ in 0..<100 where store.snapshots[account.id]?.windows.first?.used != 5 {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.snapshots[account.id]?.windows.first?.used == 5)
    #expect(await transport.calls == 1)
    network.setConnected(false)
    network.setConnected(true)
    try await Task.sleep(for: .milliseconds(40))
    #expect(await transport.calls == 1)
}

private actor WaitingClaudeTransport: UsageTransport {
    var waiting: CheckedContinuation<Void, Never>?
    var calls = 0
    func get(_ request: URLRequest) async throws -> Data {
        calls += 1
        await withCheckedContinuation { waiting = $0 }
        try Task.checkCancellation()
        return Data(#"{"five_hour":{"utilization":8}}"#.utf8)
    }
    func release() { waiting?.resume(); waiting = nil }
}
@Test @MainActor func connectivityFlapDoesNotCancelRunningClaudeRequest() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = UUID().uuidString
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let transport = WaitingClaudeTransport()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite)), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    let network = TestConnectivityMonitor()
    let scheduler = MenuBarRefreshScheduler(store: store, network: network)
    defer { scheduler.stop() }
    for _ in 0..<100 where await transport.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await transport.calls == 1)
    network.setConnected(false)
    try await Task.sleep(for: .milliseconds(40))
    network.setConnected(true)
    try await Task.sleep(for: .milliseconds(40))
    await transport.release()
    for _ in 0..<100 where store.snapshots[account.id]?.windows.first?.used != 8 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.snapshots[account.id]?.windows.first?.used == 8)
    #expect(store.errors[account.id] == nil)
    #expect(await transport.calls == 1)
}

private actor AuthenticationFailureTransport: UsageTransport {
    var fail = true
    func get(_ request: URLRequest) async throws -> Data {
        if fail { throw MonitorError.authenticationRequired("Sign-in expired. Reconnect this account.") }
        return Data(#"{"five_hour":{"utilization":8}}"#.utf8)
    }
    func recover() { fail = false }
}
@Test @MainActor func reconnectActionTracksAuthenticationFailureAndClearsAfterRecovery() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = AuthenticationFailureTransport()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Expired", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    await store.refresh()
    #expect(store.reconnectRequired.contains(account.id))
    await transport.recover()
    await store.refresh()
    #expect(!store.reconnectRequired.contains(account.id))
    #expect(store.errors[account.id] == nil)
}

@Test @MainActor func reconnectFromPopoverOpensSettingsForTheSelectedAccount() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: CountingTransport()), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Second Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    store.setMenuEnabled(account, false)
    let controller = StatusBarController(store: store)
    defer { controller.shutdown() }
    controller.reconnect(account)
    #expect(controller.settingsNavigation.reconnecting?.id == account.id)
    for _ in 0..<50 where !NSApp.windows.contains(where: { $0.title == "QuotaBar for AI Settings" && $0.attachedSheet != nil }) {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(NSApp.windows.contains { $0.title == "QuotaBar for AI Settings" && $0.isVisible && $0.attachedSheet != nil })
}

@Test @MainActor func missingKeychainItemRequiresReconnect() throws {
    do {
        _ = try MigratingCredentialVault().read(UUID())
        Issue.record("Unexpected credential for a new account ID")
    } catch MonitorError.authenticationRequired { }
    catch { Issue.record("Missing credential did not offer reconnect: \(error.localizedDescription)") }
}

private actor AuthThenTemporaryFailure: UsageTransport {
    let kind: Int
    private var calls = 0
    init(kind: Int) { self.kind = kind }
    func get(_ request: URLRequest) async throws -> Data {
        calls += 1
        if calls == 1 { throw MonitorError.authenticationRequired("Sign-in expired. Reconnect this account.") }
        if kind == 1 { throw HTTPRateLimitError(retryAt: Date().addingTimeInterval(120)) }
        throw URLError(.notConnectedToInternet)
    }
}
@Test(arguments: [0, 1, 2]) @MainActor func reconnectButtonFollowsDisplayedError(kind: Int) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let vault = MemoryVault()
    let file = dir.appendingPathComponent("accounts.json")
    let account = Account(name: "Claude", provider: .claude)
    let initial = AccountStore(file: file, vault: vault, defaults: defaults)
    try initial.save(account: account, credential: Credential(kind: .bearer, secret: "fixture"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    // A restarted app has no snapshot, matching the reported error-only card.
    let store = AccountStore(file: file, client: UsageClient(transport: AuthThenTemporaryFailure(kind: kind), claudeThrottle: kind == 0 ? ClaudeUsageThrottle(suiteName: suite) : nil), vault: vault, defaults: defaults)
    await store.refresh()
    #expect(store.reconnectRequired.contains(account.id))
    await store.refresh()
    if kind == 0 {
        // Five-minute spacing must not hide the expired sign-in or its reconnect action.
        #expect(store.errors[account.id] == "Sign-in expired. Reconnect this account.")
        #expect(store.reconnectRequired.contains(account.id))
    } else {
        #expect(store.errors[account.id] != nil)
        #expect(!store.reconnectRequired.contains(account.id))
    }
}

@MainActor private final class RemovalFailureVault: CredentialVault {
    var removalAttempts = 0
    var readIDs: [UUID] = []
    var rejectAdditionalReads = false
    func save(_ credential: Credential, id: UUID) throws {}
    func read(_ id: UUID) throws -> Credential { readIDs.append(id); if rejectAdditionalReads && readIDs.count > 1 { throw MonitorError.invalidPayload }; return Credential(kind: .bearer, secret: "test") }
    func remove(_ id: UUID) throws {
        removalAttempts += 1
        throw MonitorError.message("Keychain ownership error (-25244).")
    }
}

@Test @MainActor func removalPersistsEvenWhenKeychainCleanupFails() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("accounts.json")
    let vault = RemovalFailureVault()
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let store = AccountStore(file: file, vault: vault, defaults: defaults)
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "test"), snapshot: UsageSnapshot(plan: "Pro", windows: []))
    store.remove(account)
    #expect(store.accounts.isEmpty)
    #expect(store.snapshots[account.id] == nil)
    #expect(store.menuAccounts.isEmpty)
    #expect(AccountStore(file: file, vault: vault, defaults: defaults).accounts.isEmpty)
    #expect(vault.removalAttempts == 1)
    #expect(store.storageError?.contains("Account removed") == true)
    #expect(store.storageError?.contains("credential") == true)
    #expect(store.storageError?.contains(account.id.uuidString) == true)
    #expect(store.storageError?.contains("com.local.ai-monitor.credentials") == true)
}

@Test @MainActor func removalDoesNotTouchKeychainIfAccountListCannotBeSaved() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("accounts.json")
    let vault = RemovalFailureVault()
    let store = AccountStore(file: file, vault: vault, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "test"), snapshot: UsageSnapshot(plan: "Pro", windows: []))
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    store.remove(account)
    #expect(store.accounts == [account])
    #expect(vault.removalAttempts == 0)
    #expect(store.storageError != nil)
}

@Test @MainActor func removedQueuedAccountIsNeverFetched() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let transport = DelayedTransport()
    let vault = RemovalFailureVault()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport), vault: vault, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    vault.rejectAdditionalReads = true
    let first = Account(name: "First", provider: .codex)
    let second = Account(name: "Second", provider: .codex)
    for account in [first, second] {
        try store.save(account: account, credential: Credential(kind: .bearer, secret: "test"), snapshot: UsageSnapshot(plan: "Pro", windows: []))
    }
    let refresh = Task { await store.refresh() }
    while !(await transport.started) { await Task.yield() }
    store.remove(second)
    await transport.release()
    await refresh.value
    #expect(vault.readIDs == [first.id])
}

private actor RenewalTransport: UsageTransport {
    private let renewal: Data?
    private let expired: Set<String>
    private let holdRenewal: Bool
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiter: CheckedContinuation<Void, Never>?
    private(set) var renewals = 0
    private(set) var usageTokens: [String] = []
    init(renewal: Data?, expired: Set<String> = [], holdRenewal: Bool = false) {
        self.renewal = renewal; self.expired = expired; self.holdRenewal = holdRenewal
    }
    func get(_ request: URLRequest) async throws -> Data {
        if request.httpMethod == "POST" {
            renewals += 1
            if holdRenewal {
                await withCheckedContinuation { held = $0; heldWaiter?.resume(); heldWaiter = nil }
            }
            guard let renewal else { throw HTTPStatusError(status: 400) }
            return renewal
        }
        let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
        usageTokens.append(token)
        if expired.contains(token) { throw MonitorError.authenticationRequired("Sign-in expired. Reconnect this account.") }
        return Data(#"{"five_hour":{"utilization":5}}"#.utf8)
    }
    func waitForRenewal() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiter = $0 }
    }
    func release() { held?.resume(); held = nil }
}
@MainActor private func renewalStore(_ transport: RenewalTransport, credential: Credential) throws -> (AccountStore, MemoryVault, Account, String) {
    let suite = UUID().uuidString
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let vault = MemoryVault()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite)), vault: vault, defaults: UserDefaults(suiteName: suite)!)
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: credential, snapshot: UsageSnapshot(plan: "Max", windows: []))
    return (store, vault, account, suite)
}
@Test @MainActor func expiringSignInRenewsBeforeCheckingUsage() async throws {
    let transport = RenewalTransport(renewal: Data(#"{"access_token":"new","refresh_token":"rotated","expires_in":28800}"#.utf8))
    let (store, vault, account, suite) = try renewalStore(transport, credential: Credential(kind: .bearer, secret: "old", refreshToken: "first", expiresAt: Date().addingTimeInterval(-10)))
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    await store.refresh()
    #expect(await transport.usageTokens == ["Bearer new"])
    #expect(vault.values[account.id]?.secret == "new")
    #expect(vault.values[account.id]?.refreshToken == "rotated")
    #expect(store.errors[account.id] == nil)
}
@Test @MainActor func rejectedTokenRenewsOnceAndRetriesThroughClaudeSpacing() async throws {
    let transport = RenewalTransport(renewal: Data(#"{"access_token":"new"}"#.utf8), expired: ["Bearer old"])
    let (store, vault, account, suite) = try renewalStore(transport, credential: Credential(kind: .bearer, secret: "old", refreshToken: "first"))
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    await store.refresh()
    #expect(await transport.usageTokens == ["Bearer old", "Bearer new"])
    #expect(await transport.renewals == 1)
    #expect(vault.values[account.id]?.refreshToken == "first")
    #expect(store.errors[account.id] == nil)
    #expect(!store.reconnectRequired.contains(account.id))
}
@Test @MainActor func rejectedRenewalShowsReconnect() async throws {
    let transport = RenewalTransport(renewal: nil, expired: ["Bearer old"])
    let (store, _, account, suite) = try renewalStore(transport, credential: Credential(kind: .bearer, secret: "old", refreshToken: "revoked"))
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    await store.refresh()
    #expect(await transport.renewals == 1)
    #expect(store.reconnectRequired.contains(account.id))
    #expect(store.errors[account.id] == "Sign-in expired. Reconnect this account.")
}
@Test @MainActor func reconnectDuringRenewalKeepsTheNewSignIn() async throws {
    let transport = RenewalTransport(renewal: Data(#"{"access_token":"renewed","refresh_token":"rotated"}"#.utf8), holdRenewal: true)
    let (store, vault, account, suite) = try renewalStore(transport, credential: Credential(kind: .bearer, secret: "old", refreshToken: "first", expiresAt: Date().addingTimeInterval(-10)))
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let refresh = Task { await store.refresh() }
    await transport.waitForRenewal()
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "reconnected", refreshToken: "fresh"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    await transport.release()
    await refresh.value
    #expect(vault.values[account.id]?.secret == "reconnected")
    #expect(await transport.usageTokens.isEmpty)
    #expect(store.errors[account.id] == nil)
}

private actor ThrottledUntilReconnect: UsageTransport {
    var calls = 0
    func get(_ request: URLRequest) async throws -> Data {
        calls += 1
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer old" { throw HTTPRateLimitError(retryAt: nil) }
        return Data(#"{"five_hour":{"utilization":5}}"#.utf8)
    }
}
@Test @MainActor func reconnectDuringBackoffRestoresUsageAndRefreshSchedule() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = UUID().uuidString
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let transport = ThrottledUntilReconnect()
    let store = AccountStore(file: dir.appendingPathComponent("accounts.json"), client: UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite)), vault: MemoryVault(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let account = Account(name: "Claude", provider: .claude)
    try store.save(account: account, credential: Credential(kind: .bearer, secret: "old"), snapshot: UsageSnapshot(plan: "Max", windows: []))
    await store.refresh()
    #expect(store.errors[account.id]?.contains("Paused until") == true)
    try await store.verifyAndSave(account: account, credential: Credential(kind: .bearer, secret: "new"))
    #expect(await transport.calls == 2)
    #expect(store.errors[account.id] == nil)
    #expect(store.snapshots[account.id]?.windows.first?.used == 5)
    // Background refresh follows the new sign-in, not the old token's backoff.
    #expect(store.nextMenuRefreshDelay <= 60)
}
@Test @MainActor func lastUsageSurvivesRelaunchDuringSpacing() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let file = dir.appendingPathComponent("accounts.json")
    let vault = MemoryVault()
    let transport = CountingTransport()
    let store = AccountStore(file: file, client: UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite)), vault: vault, defaults: defaults)
    let account = Account(name: "Claude", provider: .claude)
    try await store.verifyAndSave(account: account, credential: Credential(kind: .bearer, secret: "fixture"))
    let relaunched = AccountStore(file: file, client: UsageClient(transport: transport, claudeThrottle: ClaudeUsageThrottle(suiteName: suite)), vault: vault, defaults: defaults)
    #expect(relaunched.snapshots[account.id]?.windows.first?.used == 5)
    await relaunched.refresh()
    #expect(await transport.calls == 1)
    #expect(relaunched.errors[account.id] == nil)
    #expect(relaunched.menuLabel == "95%")
    relaunched.remove(account)
    let saved = try String(contentsOf: dir.appendingPathComponent("snapshots.json"), encoding: .utf8)
    #expect(!saved.contains(account.id.uuidString))
}
