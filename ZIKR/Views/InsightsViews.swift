import Charts
import SwiftUI

/// Personal records: best day and week, longest run of active days, longest session.
struct RecordsCard: View {
    @Environment(AppStore.self) private var store
    let daily: [String: Int]
    let sessions: [TapSession]

    var body: some View {
        let r = Insights.records(daily: daily, sessions: sessions)
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.t("records.title")).font(.headline)
                if r.activeDays == 0 {
                    Text(store.t("records.empty")).font(.subheadline).foregroundStyle(.secondary)
                } else {
                    let grid = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
                    LazyVGrid(columns: grid, spacing: 10) {
                        record(icon: "trophy", value: r.bestDay.map { store.num($0.value) } ?? "—",
                               label: r.bestDay.map { store.f("records.bestDayOn", L10n.shortDate($0.key, store.language)) } ?? store.t("records.bestDay"))
                        record(icon: "calendar", value: store.num(r.bestWeek), label: store.t("records.bestWeek"))
                        record(icon: "flame", value: store.p("unit.days", r.longestStreak), label: store.t("records.longestStreak"))
                        record(icon: "timer", value: r.longestSession.map { store.num($0.taps) } ?? "—",
                               label: r.longestSession.map { store.f("records.longestSessionIn", L10n.duration(Int($0.duration))) } ?? store.t("records.longestSession"))
                    }
                }
            }
        }
    }

    private func record(icon: String, value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: icon).font(.subheadline).foregroundStyle(Color.zAccentText).accessibilityHidden(true)
            Text(value).font(.title3.weight(.semibold)).fontDesign(.rounded).foregroundStyle(Color.zPrimary)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Month grid: a dot for every day with taps, a check for days whose plan was done.
struct MonthCalendarCard: View {
    @Environment(AppStore.self) private var store
    let scope: ItemRef?
    @State private var monthOffset = 0

    var body: some View {
        let cal = Insights.calendar()
        let anchor = cal.date(byAdding: .month, value: monthOffset, to: Date()) ?? Date()
        let interval = cal.dateInterval(of: .month, for: anchor) ?? DateInterval(start: anchor, duration: 0)
        let daily = Stats.daily(store.data, ref: scope)
        let maxValue = max(1, daily.values.max() ?? 1)
        let leading = (cal.component(.weekday, from: interval.start) - cal.firstWeekday + 7) % 7
        let count = cal.range(of: .day, in: .month, for: anchor)?.count ?? 30
        let symbols = L10n.weekdaySymbols(store.language)
        let order = L10n.orderedWeekdays(store.language)

        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(anchor.formatted(.dateTime.month(.wide).year().locale(store.locale))).font(.headline)
                    Spacer()
                    Button { monthOffset -= 1 } label: { Image(systemName: "chevron.left").frame(width: 36, height: 36) }
                        .accessibilityLabel(store.t("calendar.previous"))
                    Button { monthOffset += 1 } label: { Image(systemName: "chevron.right").frame(width: 36, height: 36) }
                        .disabled(monthOffset >= 0)
                        .accessibilityLabel(store.t("calendar.next"))
                }
                let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(order, id: \.self) { day in
                        Text(symbols[day - 1]).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.6)
                    }
                    ForEach(0..<(leading + count), id: \.self) { index in
                        if index < leading {
                            Color.clear.frame(height: 34)
                        } else {
                            let date = cal.date(byAdding: .day, value: index - leading, to: interval.start) ?? interval.start
                            dayCell(date: date, daily: daily, maxValue: maxValue)
                        }
                    }
                }
            }
        }
    }

    private func dayCell(date: Date, daily: [String: Int], maxValue: Int) -> some View {
        let key = DayKey.key(date)
        let value = daily[key] ?? 0
        let planDone: Bool = {
            guard let scope else { return false }
            return Insights.isPlanned(store.data, scope, on: date) && Insights.isDayDone(store.data, scope, day: key)
        }()
        let isToday = Calendar.current.isDateInToday(date)
        return ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(value > 0 ? Color.zBead.opacity(0.25 + 0.6 * Double(value) / Double(maxValue)) : Color.zBeadDim.opacity(0.5))
            if planDone {
                Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(Color.zOnPrimary)
            } else {
                Text("\(Calendar.current.component(.day, from: date))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(value > 0 ? Color.zOnPrimary : Color.secondary)
            }
        }
        .frame(height: 34)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.zAccent, lineWidth: isToday ? 2 : 0))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(date.formatted(.dateTime.day().month(.wide).locale(store.locale)))
        .accessibilityValue(planDone ? store.t("plan.doneToday") : store.num(value))
    }
}

/// The last sessions: when, how many taps, how long and the pace.
struct SessionsCard: View {
    @Environment(AppStore.self) private var store
    let sessions: [TapSession]

    var body: some View {
        let recent = Array(sessions.sorted { $0.start > $1.start }.prefix(8))
        if !recent.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text(store.t("sessions.title")).font(.headline)
                    ForEach(Array(recent.enumerated()), id: \.offset) { _, session in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(session.start.formatted(.dateTime.day().month().hour().minute().locale(store.locale)))
                                    .font(.subheadline)
                                Text(L10n.duration(Int(session.duration))).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(store.num(session.taps)).font(.subheadline.monospacedDigit().weight(.semibold))
                                if let pace = session.pace {
                                    Text(store.f("sessions.pace", store.num(Int(pace.rounded()))))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Text(store.t("sessions.footer")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Week / month summary (opened from the summary notification) and the year in numbers.
struct SummarySheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let period: SummaryPeriod

    var body: some View {
        let cal = Insights.calendar()
        let now = Date()
        let year = cal.component(.year, from: now)
        // The notification arrives at the start of a week/month: show the one that just ended.
        let interval: DateInterval = {
            switch period {
            case .week: return cal.dateInterval(of: .weekOfYear, for: cal.date(byAdding: .day, value: -7, to: now) ?? now) ?? Insights.thisWeek()
            case .month: return cal.dateInterval(of: .month, for: cal.date(byAdding: .month, value: -1, to: now) ?? now) ?? Insights.thisMonth()
            case .year: return Insights.year(year)
            }
        }()
        let summary = Insights.summary(store.data, in: interval)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(title(interval)).font(.title2.weight(.semibold))
                    let grid = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
                    LazyVGrid(columns: grid, spacing: 10) {
                        StatTile(value: store.num(summary.taps), label: store.t("summary.taps"), icon: "hand.tap")
                        StatTile(value: store.p("unit.days", summary.activeDays), label: store.t("summary.activeDays"), icon: "calendar")
                        StatTile(value: store.num(summary.completions), label: store.t("summary.completions"), icon: "checkmark.seal")
                        StatTile(value: L10n.duration(summary.seconds), label: store.t("summary.time"), icon: "stopwatch")
                    }
                    if let top = summary.topTitle {
                        Card {
                            Label(store.f("summary.top", top), systemImage: "star").font(.subheadline)
                        }
                    }
                    if period == .year {
                        let months = Insights.monthlyTotals(store.data, year: year)
                        Card {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(store.t("summary.byMonth")).font(.headline)
                                Chart(Array(months.enumerated()), id: \.offset) { index, value in
                                    BarMark(x: .value("m", index + 1), y: .value("v", value))
                                        .foregroundStyle(Color.zPrimary.gradient)
                                        .cornerRadius(3)
                                }
                                .chartXAxis { AxisMarks(values: Array(1...12)) }
                                .frame(height: 160)
                            }
                        }
                        let r = Insights.records(daily: Stats.overallDaily(store.data), sessions: Insights.allSessions(store.data))
                        Card {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(store.t("records.title")).font(.headline)
                                Text(store.f("summary.yearStreak", store.p("unit.days", r.longestStreak))).font(.subheadline)
                                if let best = r.bestDay {
                                    Text(store.f("summary.yearBest", store.num(best.value), L10n.shortDate(best.key, store.language))).font(.subheadline)
                                }
                            }
                        }
                    }
                    Text(store.t("summary.note")).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .background(Color.zBackground.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(store.t("common.done")) { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    if let image = shareImage(summary: summary, title: title(interval)) {
                        ShareLink(item: image, preview: SharePreview(title(interval), image: image)) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel(store.t("summary.share"))
                    }
                }
            }
        }
    }

    private func title(_ interval: DateInterval) -> String {
        switch period {
        case .week:
            let end = interval.end.addingTimeInterval(-1)
            return store.f("summary.weekOf", interval.start.formatted(.dateTime.day().month().locale(store.locale)),
                           end.formatted(.dateTime.day().month().locale(store.locale)))
        case .month:
            return interval.start.formatted(.dateTime.month(.wide).year().locale(store.locale))
        case .year:
            return store.f("summary.yearTitle", String(Insights.calendar().component(.year, from: interval.start)))
        }
    }

    /// A small card rendered on the device for sharing (no data leaves the app unless the person shares it).
    @MainActor
    private func shareImage(summary: Insights.Summary, title: String) -> Image? {
        let card = VStack(alignment: .leading, spacing: 10) {
            Text("ZIKR").font(.caption.weight(.bold)).foregroundStyle(Color.zAccent)
            Text(title).font(.title3.weight(.semibold))
            Text(store.num(summary.taps)).font(.system(size: 48, weight: .semibold, design: .rounded)).foregroundStyle(Color.zPrimary)
            Text(store.p("unit.days", summary.activeDays)).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 360, alignment: .leading)
        .background(Color.zSurface)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        return renderer.uiImage.map { Image(uiImage: $0) }
    }
}
