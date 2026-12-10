import Foundation
import Testing
@testable import ZIKR

private func counter(_ title: String) throws -> Counter {
    try CounterEngine.create(title: title, initial: 0, goal: nil, interval: nil, dailyGoal: nil, note: "")
}

@Suite("1.1: safe loading")
struct SafeLoadingTests {
    @Test func unreadableFileIsNotQuarantined() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zikr-v11-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = DataFile(directory: dir)
        try file.update { $0.onboardingDone = true }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.url.path) }
        guard case .unavailable = file.load() else {
            Issue.record("expected .unavailable")
            return
        }
        #expect(FileManager.default.fileExists(atPath: file.url.path))
        #expect(file.quarantinedFiles().isEmpty)
    }

    @Test func dailySnapshotIsNotOverwritten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zikr-v11-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = DataFile(directory: dir)
        try file.update { $0.onboardingDone = true }
        file.makeDailySnapshot()
        try file.update { $0.onboardingDone = false }
        file.makeDailySnapshot()
        let raw = try Data(contentsOf: try #require(file.snapshots().first).url)
        #expect(try DataFile.decode(raw).0.onboardingDone == true)
    }
}

@Suite("1.1: merge")
struct MergeTests {
    @Test func historyFromBothDevicesIsKept() throws {
        var a = ZikrData()
        var c = try counter("A")
        c.daily = ["2026-12-01": 5, "2026-12-02": 1]
        a.counters = [c]
        var b = a
        b.counters[0].daily = ["2026-12-02": 7, "2026-12-03": 2]
        let other = try counter("B")
        b.counters.append(other)
        let merged = DataMerge.merge(local: a, remote: b)
        #expect(merged.counters.count == 2)
        #expect(merged.counters[0].daily == ["2026-12-01": 5, "2026-12-02": 7, "2026-12-03": 2])
    }

    @Test func deletedItemsStayDeleted() throws {
        var a = ZikrData()
        let c = try counter("A")
        a.counters = [c]
        var b = a
        Actions.delete(.counter(c.id), in: &b)
        #expect(DataMerge.merge(local: a, remote: b).counters.isEmpty)
        #expect(DataMerge.merge(local: b, remote: a).counters.isEmpty)
    }

    @Test func newerTitleWins() throws {
        var a = ZikrData()
        var c = try counter("Old")
        c.updatedAt = Date(timeIntervalSince1970: 1)
        a.counters = [c]
        var b = a
        b.counters[0].title = "New"
        b.counters[0].updatedAt = Date(timeIntervalSince1970: 2)
        #expect(DataMerge.merge(local: a, remote: b).counters[0].title == "New")
    }
}

@Suite("1.1: sessions, plan, records")
struct InsightsTests {
    @Test func sessionsSplitOnLongPause() throws {
        var c = try counter("A")
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        try CounterEngine.tap(&c, now: t0)
        try CounterEngine.tap(&c, now: t0.addingTimeInterval(60))
        try CounterEngine.tap(&c, now: t0.addingTimeInterval(60 + TapSession.gap + 1))
        #expect(c.extras.sessions.map(\.taps) == [2, 1])
        try CounterEngine.undo(&c)
        #expect(c.extras.sessions.map(\.taps) == [2])
    }

    @Test func dayDoneRules() throws {
        var data = ZikrData()
        var c = try counter("A")
        c.dailyGoal = 3
        c.daily = ["2026-12-10": 2]
        data.counters = [c]
        #expect(!Insights.isDayDone(data, .counter(c.id), day: "2026-12-10"))
        data.counters[0].daily["2026-12-10"] = 3
        #expect(Insights.isDayDone(data, .counter(c.id), day: "2026-12-10"))
    }

    @Test func records() {
        let daily = ["2026-12-01": 3, "2026-12-02": 9, "2026-12-03": 9, "2026-12-05": 1]
        let r = Insights.records(daily: daily, sessions: [])
        #expect(r.bestDay?.key == "2026-12-02")
        #expect(r.longestStreak == 3)
        #expect(r.activeDays == 4)
    }
}

@Suite("1.1: watch emulation")
struct WatchEmulationTests {
    @Test func undoAtStepStartGoesBack() {
        var item = WatchItem(id: "program:x", kind: .program, title: "P", value: 0, goal: nil, interval: nil,
                             steps: [WatchStep(title: "A", target: 3), WatchStep(title: "B", target: 2)],
                             stepIndex: 1, today: 3, pinned: false)
        _ = WatchEmulation.apply(-1, to: &item)
        #expect(item.stepIndex == 0)
        #expect(item.value == 2)
    }
}
