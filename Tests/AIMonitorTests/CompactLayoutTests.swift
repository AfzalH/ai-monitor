import Testing
import MonitorCore
@testable import AIMonitor

@Test func compactLimitsShowThreeByDefaultPreferringAccountWidePeriods() {
    let windows = [QuotaWindow("Sonnet · Weekly", used: 9), QuotaWindow("Monthly", used: 10), QuotaWindow("Weekly", used: 2), QuotaWindow("5 hours", used: 3)]
    #expect(CompactLimits.primaryIndices(windows) == [3, 2, 1])
    let fourScoped = [QuotaWindow("5 hours", used: 3), QuotaWindow("Weekly", used: 2), QuotaWindow("Sonnet · Weekly", used: 9), QuotaWindow("Opus · Weekly", used: 4)]
    #expect(CompactLimits.primaryIndices(fourScoped) == [0, 1, 2])
    #expect(CompactLimits.primaryIndices([QuotaWindow("Weekly", used: 2), QuotaWindow("Monthly", used: 4)]) == [0, 1])
    #expect(CompactLimits.primaryIndices([QuotaWindow("Monthly", used: 4)]) == [0])
    #expect(CompactLimits.primaryIndices([]).isEmpty)
}


import AppKit

@Test func popoutPreservesNativePlacementAndFitsStatusDisplay() {
    let screen = NSRect(x: 100, y: 50, width: 1200, height: 800)
    func origin(_ x: CGFloat, width: CGFloat = 520) -> NSPoint {
        PopoutPlacement.origin(frame: NSRect(x: x, y: 550, width: width, height: 300), screen: screen)
    }
    #expect(origin(370) == NSPoint(x: 370, y: 550))
    #expect(origin(1250).x + 520 == screen.maxX - 8)
    #expect(origin(0).x == screen.minX + 8)
    #expect(origin(0, width: 1200).x == screen.minX)
}
