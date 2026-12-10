import Foundation

/// Derived numbers for gentle motivation: longer goals, the day plan, personal records and the
/// year in numbers. Pure functions over the data; nothing here is stored.
enum Insights {
    // MARK: Item access

    static func daily(_ data: ZikrData, _ ref: ItemRef) -> [String: Int] {
        switch ref.kind {
        case .counter: return data.counter(ref.id)?.daily ?? [:]
        case .program: return data.program(ref.id)?.daily ?? [:]
        }
    }

    static func extras(_ data: ZikrData, _ ref: ItemRef) -> ItemExtras {
        switch ref.kind {
        case .counter: return data.counter(ref.id)?.extras ?? ItemExtras()
        case .program: return data.program(ref.id)?.extras ?? ItemExtras()
        }
    }

    /// What longer goals count: taps for a counter, completed runs for a program.
    static func goalSeries(_ data: ZikrData, _ ref: ItemRef) -> [String: Int] {
        switch ref.kind {
        case .counter: return data.counter(ref.id)?.daily ?? [:]
        case .program: return data.program(ref.id)?.completions ?? [:]
        }
    }

    // MARK: Week / month

    static func calendar() -> Calendar {
        var c = DayKey.calendar()
        c.firstWeekday = 2 // Monday, as in ru/uz
        return c
    }

    static func sum(_ series: [String: Int], in interval: DateInterval, calendar: Calendar = Insights.calendar()) -> Int {
        var total = 0
        var day = calendar.startOfDay(for: interval.start)
        while day < interval.end {
            total += series[DayKey.key(day, calendar: calendar)] ?? 0
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return total
    }

    static func thisWeek(_ now: Date = Date()) -> DateInterval {
        calendar().dateInterval(of: .weekOfYear, for: now) ?? DateInterval(start: now, duration: 7 * 86_400)
    }

    static func thisMonth(_ now: Date = Date()) -> DateInterval {
        calendar().dateInterval(of: .month, for: now) ?? DateInterval(start: now, duration: 30 * 86_400)
    }

    struct GoalProgress: Equatable {
        var value: Int
        var goal: Int
        var done: Bool { value >= goal }
        var fraction: Double { min(1, Double(value) / Double(max(1, goal))) }
    }

    static func weekly(_ data: ZikrData, _ ref: ItemRef, now: Date = Date()) -> GoalProgress? {
        guard let goal = extras(data, ref).weeklyGoal, goal > 0 else { return nil }
        return GoalProgress(value: sum(goalSeries(data, ref), in: thisWeek(now)), goal: goal)
    }

    static func monthly(_ data: ZikrData, _ ref: ItemRef, now: Date = Date()) -> GoalProgress? {
        guard let goal = extras(data, ref).monthlyGoal, goal > 0 else { return nil }
        return GoalProgress(value: sum(goalSeries(data, ref), in: thisMonth(now)), goal: goal)
    }

    // MARK: Day plan

    /// Whether the item's work for a day is done: a program completed at least once, a counter
    /// reached its daily goal (or, without one, was used that day).
    static func isDayDone(_ data: ZikrData, _ ref: ItemRef, day: String) -> Bool {
        switch ref.kind {
        case .program:
            return (data.program(ref.id)?.completions[day] ?? 0) > 0
        case .counter:
            guard let c = data.counter(ref.id) else { return false }
            let taps = c.daily[day] ?? 0
            if let goal = c.dailyGoal { return taps >= goal }
            return taps > 0
        }
    }

    static func isPlanned(_ data: ZikrData, _ ref: ItemRef, on date: Date) -> Bool {
        let days = extras(data, ref).planDays
        guard !days.isEmpty else { return false }
        return days.contains(DayKey.calendar().component(.weekday, from: date))
    }

    struct PlanEntry: Identifiable, Equatable {
        var ref: ItemRef
        var title: String
        var done: Bool
        var id: String { ref.storageString }
    }

    /// Items planned for today, with their done state.
    static func todayPlan(_ data: ZikrData, now: Date = Date()) -> [PlanEntry] {
        let day = DayKey.key(now)
        let refs = data.activeCounters.map { ItemRef.counter($0.id) } + data.activePrograms.map { ItemRef.program($0.id) }
        return refs.filter { isPlanned(data, $0, on: now) }.map {
            PlanEntry(ref: $0, title: data.title(of: $0) ?? "", done: isDayDone(data, $0, day: day))
        }
    }

    // MARK: Records

    struct Records: Equatable {
        var bestDay: (key: String, value: Int)?
        var bestWeek: Int
        var longestStreak: Int
        var longestSession: TapSession?
        var activeDays: Int

        static func == (a: Records, b: Records) -> Bool {
            a.bestDay?.key == b.bestDay?.key && a.bestDay?.value == b.bestDay?.value && a.bestWeek == b.bestWeek
                && a.longestStreak == b.longestStreak && a.longestSession == b.longestSession && a.activeDays == b.activeDays
        }
    }

    static func records(daily: [String: Int], sessions: [TapSession]) -> Records {
        let positive = daily.filter { $0.value > 0 }
        // Ties go to the earlier day so the record is stable.
        let best = positive.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }
        let cal = calendar()
        var weeks: [String: Int] = [:]
        for (key, value) in positive {
            guard let date = DayKey.date(key, calendar: cal) else { continue }
            let comps = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
            weeks["\(comps.yearForWeekOfYear ?? 0)-\(comps.weekOfYear ?? 0)", default: 0] += value
        }
        // Longest run of consecutive active days.
        let dates = positive.keys.compactMap { DayKey.date($0, calendar: cal) }.map { cal.startOfDay(for: $0) }.sorted()
        var longest = 0, run = 0
        var previous: Date?
        for d in dates {
            if let p = previous, let next = cal.date(byAdding: .day, value: 1, to: p), cal.isDate(next, inSameDayAs: d) {
                run += 1
            } else {
                run = 1
            }
            longest = max(longest, run)
            previous = d
        }
        return Records(bestDay: best.map { ($0.key, $0.value) }, bestWeek: weeks.values.max() ?? 0,
                       longestStreak: longest, longestSession: sessions.max { $0.taps < $1.taps },
                       activeDays: positive.count)
    }

    static func allSessions(_ data: ZikrData) -> [TapSession] {
        data.counters.flatMap(\.extras.sessions) + data.programs.flatMap(\.extras.sessions)
    }

    // MARK: Period summary (weekly / monthly notifications, year in numbers)

    struct Summary: Equatable {
        var taps: Int
        var activeDays: Int
        var completions: Int
        var seconds: Int
        var topTitle: String?
    }

    static func summary(_ data: ZikrData, in interval: DateInterval) -> Summary {
        let cal = calendar()
        let overall = Stats.overallDaily(data)
        var activeDays = 0
        var day = cal.startOfDay(for: interval.start)
        while day < interval.end {
            if (overall[DayKey.key(day, calendar: cal)] ?? 0) > 0 { activeDays += 1 }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        let completions = data.programs.reduce(0) { $0 + sum($1.completions, in: interval) }
        let seconds = data.counters.reduce(0) { $0 + sum($1.seconds, in: interval) }
            + data.programs.reduce(0) { $0 + sum($1.seconds, in: interval) }
        var top: (String, Int)?
        for c in data.counters { let v = sum(c.daily, in: interval); if v > (top?.1 ?? 0) { top = (c.title, v) } }
        for p in data.programs { let v = sum(p.daily, in: interval); if v > (top?.1 ?? 0) { top = (p.title, v) } }
        return Summary(taps: sum(overall, in: interval), activeDays: activeDays, completions: completions,
                       seconds: seconds, topTitle: top?.0)
    }

    static func year(_ year: Int) -> DateInterval {
        let cal = calendar()
        let start = cal.date(from: DateComponents(year: year, month: 1, day: 1)) ?? Date()
        let end = cal.date(from: DateComponents(year: year + 1, month: 1, day: 1)) ?? start.addingTimeInterval(365 * 86_400)
        return DateInterval(start: start, end: end)
    }

    /// Taps per month of a year (12 values).
    static func monthlyTotals(_ data: ZikrData, year: Int) -> [Int] {
        let cal = calendar()
        let overall = Stats.overallDaily(data)
        return (1...12).map { month in
            guard let start = cal.date(from: DateComponents(year: year, month: month, day: 1)),
                  let interval = cal.dateInterval(of: .month, for: start) else { return 0 }
            return sum(overall, in: interval)
        }
    }
}
