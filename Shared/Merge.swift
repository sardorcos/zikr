import Foundation

/// Merges the data of two devices (iCloud sync). Per-day history is combined day by day, so taps
/// made on either device are kept; for settings-like fields (title, goals, look, current value)
/// the version edited most recently wins. Deleted items stay deleted.
///
/// Known limit: if both devices counted the same item on the same day while offline, that day keeps
/// the larger of the two numbers rather than their sum (history stores totals per day, not taps).
enum DataMerge {
    static func merge(local: ZikrData, remote: ZikrData) -> ZikrData {
        var out = local
        out.onboardingDone = local.onboardingDone || remote.onboardingDone
        out.deleted = local.deleted.merging(remote.deleted) { max($0, $1) }
        let tombstones = out.deleted
        // An item edited (or restored) after it was deleted elsewhere comes back; otherwise it stays deleted.
        func isGone(_ key: String, updatedAt: Date) -> Bool {
            guard let deletedAt = tombstones[key] else { return false }
            return deletedAt >= updatedAt
        }

        var counters: [Counter] = []
        let remoteCounters = Dictionary(remote.counters.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UUID>()
        for c in local.counters {
            seen.insert(c.id)
            counters.append(remoteCounters[c.id].map { mergeCounter(c, $0) } ?? c)
        }
        counters += remote.counters.filter { !seen.contains($0.id) }
        out.counters = counters.filter { !isGone(ItemRef.counter($0.id).storageString, updatedAt: $0.updatedAt) }

        var programs: [Program] = []
        let remotePrograms = Dictionary(remote.programs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        seen = []
        for p in local.programs {
            seen.insert(p.id)
            programs.append(remotePrograms[p.id].map { mergeProgram(p, $0) } ?? p)
        }
        programs += remote.programs.filter { !seen.contains($0.id) }
        out.programs = programs.filter { !isGone(ItemRef.program($0.id).storageString, updatedAt: $0.updatedAt) }

        // Settings, reminders and the current item are per device: keep the local ones.
        out.reminders = local.reminders.filter { out.isLive($0.target) }
        if let active = out.active, !out.isLive(active) { out.active = nil }
        out.active = Actions.resolvedActive(out)
        return out
    }

    /// Whether two data sets agree on everything that sync carries (per-device settings ignored).
    static func syncedEqual(_ a: ZikrData, _ b: ZikrData) -> Bool {
        a.counters == b.counters && a.programs == b.programs && a.deleted == b.deleted && a.onboardingDone == b.onboardingDone
    }

    static func maxMerge(_ a: [String: Int], _ b: [String: Int]) -> [String: Int] {
        a.merging(b) { max($0, $1) }
    }

    static func mergeSessions(_ a: [TapSession], _ b: [TapSession]) -> [TapSession] {
        var byStart: [Date: TapSession] = [:]
        for s in a + b {
            if let existing = byStart[s.start], existing.taps >= s.taps { continue }
            byStart[s.start] = s
        }
        return Array(byStart.values.sorted { $0.start < $1.start }.suffix(ItemExtras.maxSessions))
    }

    static func mergeCounter(_ a: Counter, _ b: Counter) -> Counter {
        var base = a.updatedAt >= b.updatedAt ? a : b
        base.daily = maxMerge(a.daily, b.daily)
        base.seconds = maxMerge(a.seconds, b.seconds)
        let journal = Dictionary((a.journal + b.journal).map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        base.journal = Array(journal.values.sorted { $0.at < $1.at }.suffix(Limits.journal))
        base.extras.sessions = mergeSessions(a.extras.sessions, b.extras.sessions)
        base.createdAt = min(a.createdAt, b.createdAt)
        return base
    }

    static func mergeProgram(_ a: Program, _ b: Program) -> Program {
        var base = a.updatedAt >= b.updatedAt ? a : b
        base.daily = maxMerge(a.daily, b.daily)
        base.completions = maxMerge(a.completions, b.completions)
        base.seconds = maxMerge(a.seconds, b.seconds)
        base.extras.sessions = mergeSessions(a.extras.sessions, b.extras.sessions)
        base.createdAt = min(a.createdAt, b.createdAt)
        return base
    }
}
