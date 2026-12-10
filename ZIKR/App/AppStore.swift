import Observation
import SwiftUI
import UIKit
import WidgetKit

enum SummaryPeriod: String, Identifiable {
    case week, month, year
    var id: String { rawValue }
}

enum AppTab: Hashable {
    case home, items, stats, settings
}

enum LoadIssue: Equatable {
    case corrupt(URL?)
    case newerVersion(Int)
    /// The file exists but cannot be read yet (iPhone not unlocked since reboot). Retried automatically.
    case unavailable
}

struct AlertInfo: Identifiable {
    enum Action { case openNotificationSettings }
    let id = UUID()
    var title: String
    var message: String
    var action: Action? = nil
}

struct CompletionInfo: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var programID: UUID
}

enum StarterChoice: CaseIterable, Identifiable {
    case freeCount, goal100, program
    var id: Self { self }
}

/// Routes a tapped notification to the store, even if it arrives before the UI exists.
@MainActor
enum NotificationRouter {
    static var pending: String?
    static var handler: (@MainActor (String) -> Void)?

    static func route(_ ref: String) {
        if let handler { handler(ref) } else { pending = ref }
    }
}

/// Single source of truth for the UI. Every change is applied to memory immediately (instant
/// UI) and replayed onto the shared file by `SyncEngine`.
@Observable
@MainActor
final class AppStore {
    private(set) var data: ZikrData {
        // Every change (taps, edits, widget/intent changes adopted from disk) refreshes the watch.
        didSet { WatchBridge.shared.scheduleSnapshot() }
    }
    var loadIssue: LoadIssue?
    var alert: AlertInfo?
    var tab: AppTab = .home
    var completion: CompletionInfo?
    var nightModePresented = false
    var recoveredElements = 0
    private(set) var timerRef: ItemRef?
    private(set) var timerStart: Date?
    private(set) var liveActivityRef: ItemRef?
    /// Changes when a program is completed inside night mode (the sheet cannot be shown there).
    private(set) var nightCompletionToken = 0
    /// Bumped at midnight / time-zone change; views that show "today" read it so they refresh.
    private(set) var dayRefresh = 0
    /// Set when a summary notification is opened; the Statistics tab shows that summary.
    var summaryPeriod: SummaryPeriod?
    private(set) var cloudStatus: CloudSync.Status = .off

    @ObservationIgnored let file: DataFile
    @ObservationIgnored let haptics = Haptics()
    @ObservationIgnored let liveActivity = LiveActivityController()
    @ObservationIgnored private let sync: SyncEngine
    @ObservationIgnored private var darwinObserver: DarwinObserver?
    @ObservationIgnored private var inFlight = 0
    @ObservationIgnored private var lastWidgetReload = Date.distantPast
    @ObservationIgnored private var widgetReloadScheduled = false
    @ObservationIgnored private var lastLiveUpdate = Date.distantPast
    @ObservationIgnored private var liveUpdateScheduled = false
    @ObservationIgnored private var lastFailureAlert = Date.distantPast
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var reminderTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundSaveID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var lastSeenDay = DayKey.key(Date())
    @ObservationIgnored private var syncEpoch = 0
    @ObservationIgnored private var protectedDataObserver: NSObjectProtocol?

    init(file: DataFile = .shared) {
        self.file = file
        self.sync = SyncEngine(file: file)
        var issue: LoadIssue?
        var recovered = 0
        switch file.load() {
        case .missing:
            data = ZikrData()
        case .loaded(let loaded, let dropped):
            data = loaded
            recovered = dropped
        case .corrupt(let url):
            data = ZikrData()
            issue = .corrupt(url)
        case .newerVersion(let version):
            data = ZikrData()
            issue = .newerVersion(version)
        case .unavailable:
            data = ZikrData()
            issue = .unavailable
        }
        loadIssue = issue
        recoveredElements = recovered
        if issue != nil { sync.setBlocked(true) }
        #if DEBUG
        if ScreenshotDemo.isActive {
            // Simulator screenshots for App Store: demo content, never persisted.
            data = ScreenshotDemo.data(language: data.settings.language ?? AppLanguage.preferred())
            loadIssue = nil
            recoveredElements = 0
            sync.setBlocked(true)
            tab = ScreenshotDemo.tab
            nightModePresented = ScreenshotDemo.night
        }
        #endif

        sync.onCommitted = { [weak self] result, count, epoch in
            guard let self, epoch == self.syncEpoch else { return }
            self.didCommit(result, count: count)
        }
        // Data locked at launch (before first unlock): load it as soon as it becomes readable.
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryUnavailableLoad() }
        }
        sync.onFailure = { [weak self] error in self?.didFailToSave(error) }
        darwinObserver = DarwinObserver(name: DarwinNotifier.name) { [weak self] in self?.reloadFromDisk() }
        NotificationRouter.handler = { [weak self] ref in self?.openFromNotification(ref) }
        if let pending = NotificationRouter.pending {
            NotificationRouter.pending = nil
            openFromNotification(pending)
        }
        liveActivityRef = currentLiveRef()
        connectWatch()
        CloudSync.shared.onStatus = { [weak self] status in self?.cloudStatus = status }
    }

    // MARK: iCloud

    /// Downloads the iCloud copy, merges it into the live data (through the normal mutation
    /// pipeline, so the disk gets exactly what is shown) and uploads the result.
    func syncWithCloud() {
        guard data.settings.iCloudSync, loadIssue == nil else { return }
        Task {
            await CloudSync.shared.sync { [weak self] remote in
                guard let self, self.loadIssue == nil, self.data.settings.iCloudSync else { return nil }
                if let remote {
                    self.attempt { d in d = DataMerge.merge(local: d, remote: remote) }
                }
                return self.data
            }
        }
    }

    func setICloudSync(_ value: Bool) {
        attempt { d in d.settings.iCloudSync = value }
        if value { syncWithCloud() } else { cloudStatus = .off }
    }

    // MARK: Apple Watch

    private func connectWatch() {
        let bridge = WatchBridge.shared
        bridge.makeSnapshot = { [weak self] in
            guard let self else { return .empty }
            return WatchSnapshot.from(self.data, language: self.language)
        }
        bridge.applyTap = { [weak self] tap in self?.applyWatchTap(tap) ?? .retryLater }
        bridge.isSaved = { [weak self] in self?.inFlight == 0 }
        bridge.activate()
    }

    /// A tap or undo made on the watch, attributed to the moment it happened on the wrist.
    @discardableResult
    func applyWatchTap(_ tap: WatchTap) -> WatchBridge.ApplyResult {
        // Data not readable/writable right now: keep the tap on the watch and retry later.
        guard loadIssue == nil else { return .retryLater }
        guard let ref = ItemRef(storageString: tap.ref), data.isLive(ref) else { return .rejected }
        let at = min(tap.at, Date())
        let result: Result<Void, Error> = tap.delta < 0
            ? mutate { d in _ = try Actions.undo(&d, ref: ref, now: at) }
            : mutate { d in _ = try Actions.tap(&d, ref: ref, now: at) }
        if case .success = result { scheduleLiveActivityUpdate(); return .applied }
        // e.g. nothing to undo, or the value limit: the tap can never apply.
        return .rejected
    }

    // MARK: Localization helpers

    var language: AppLanguage { data.settings.language ?? AppLanguage.preferred() }
    var locale: Locale { language.locale }
    func t(_ key: String) -> String { L10n.t(key, language) }
    func f(_ key: String, _ args: String...) -> String { L10n.format(key, language, args) }
    func p(_ key: String, _ count: Int) -> String { L10n.plural(key, count, language) }
    func num(_ value: Int) -> String { L10n.number(value, language) }

    var colorScheme: ColorScheme? {
        switch data.settings.appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    // MARK: Derived state

    var activeRef: ItemRef? { Actions.resolvedActive(data) }
    var activeStatus: ItemStatus? { Actions.status(data, ref: activeRef) }
    var hasItems: Bool { !data.activeCounters.isEmpty || !data.activePrograms.isEmpty }

    // MARK: Core mutation pipeline

    @discardableResult
    private func mutate<T>(_ body: @escaping (inout ZikrData) throws -> T) -> Result<T, Error> {
        guard loadIssue == nil else { return .failure(PersistenceError.corrupt) }
        var copy = data
        do {
            let value = try body(&copy)
            data = copy
            inFlight += 1
            sync.enqueue { d in _ = try body(&d) }
            return .success(value)
        } catch {
            return .failure(error)
        }
    }

    /// Throws to the caller (forms show the message inline).
    @discardableResult
    func run<T>(_ body: @escaping (inout ZikrData) throws -> T) throws -> T {
        try mutate(body).get()
    }

    /// Shows an alert on failure.
    @discardableResult
    func attempt(_ body: @escaping (inout ZikrData) throws -> Void) -> Bool {
        switch mutate(body) {
        case .success: return true
        case .failure(let error): show(error); return false
        }
    }

    private func didCommit(_ result: ZikrData, count: Int) {
        inFlight = max(0, inFlight - count)
        reloadWidgetsSoon()
        // Everything applied so far is on disk: watch taps can now be acknowledged.
        if inFlight == 0 { WatchBridge.shared.confirmSaved() }
        // Adopt the file state (which may include widget/intent changes) once nothing newer is pending.
        if inFlight == 0 && result != data {
            data = result
            scheduleLiveActivityUpdate()
        }
    }

    private func didFailToSave(_ error: Error) {
        guard Date().timeIntervalSince(lastFailureAlert) > 30 else { return }
        lastFailureAlert = Date()
        alert = AlertInfo(title: t("common.error"), message: t("error.saveFailed"))
    }

    func reloadFromDisk() {
        guard loadIssue == nil, inFlight == 0 else { return }
        #if DEBUG
        if ScreenshotDemo.isActive { return }
        #endif
        sync.reload { [weak self] fresh in
            guard let self, let fresh, self.inFlight == 0, fresh != self.data else { return }
            self.data = fresh
            // The change came from a widget, Control Center or Siri: keep the Lock Screen in step.
            self.scheduleLiveActivityUpdate()
        }
    }

    func message(for error: Error) -> String {
        if let engine = error as? EngineError { return t(engine.messageKey) }
        if let persistence = error as? PersistenceError {
            switch persistence {
            case .corrupt, .unsupportedFormat, .invalidBackup: return t("error.backupInvalid")
            case .newerVersion: return t("error.backupNewer")
            case .tooLarge: return t("error.backupTooLarge")
            }
        }
        return t("error.saveFailed")
    }

    func show(_ error: Error) {
        alert = AlertInfo(title: t("common.error"), message: message(for: error))
    }

    // MARK: Scene lifecycle

    /// Re-reads the file after it was unreadable at launch. Never writes anything itself.
    func retryUnavailableLoad() {
        guard loadIssue == .unavailable else { return }
        switch file.load() {
        case .missing:
            loadIssue = nil
            sync.setBlocked(false)
        case .loaded(let loaded, let dropped):
            data = loaded
            recoveredElements = dropped
            loadIssue = nil
            sync.setBlocked(false)
            resyncReminders()
            WidgetCenter.shared.reloadAllTimelines()
        case .corrupt(let url):
            loadIssue = .corrupt(url)
        case .newerVersion(let version):
            loadIssue = .newerVersion(version)
        case .unavailable:
            break
        }
    }

    func sceneBecameActive() {
        retryUnavailableLoad()
        syncWithCloud()
        haptics.prepare()
        if DayKey.key(Date()) != lastSeenDay { refreshForNewDay() }
        reloadFromDisk()
        liveActivityRef = currentLiveRef()
    }

    func sceneEnteredBackground() {
        // Today's progress may have met a goal: smart reminders for today are dropped.
        resyncReminders()
        syncWithCloud()
        idleTask?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        pauseTimer()
        pushLiveActivity()
        // Write off the main thread; a background task keeps the app alive until it is done.
        endBackgroundSave()
        backgroundSaveID = UIApplication.shared.beginBackgroundTask(withName: "zikr.save") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundSave() }
        }
        sync.flushAsync { [weak self] in
            guard let self else { return }
            self.file.makeDailySnapshot()
            WidgetCenter.shared.reloadAllTimelines()
            self.endBackgroundSave()
        }
    }

    private func endBackgroundSave() {
        guard backgroundSaveID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundSaveID)
        backgroundSaveID = .invalid
    }

    // MARK: Counting

    func tap() {
        guard let ref = activeRef else { return }
        let now = Date()
        switch mutate({ d in try Actions.tap(&d, ref: ref, now: now) }) {
        case .success(let result):
            if data.settings.haptics { haptics.play(result.outcome) }
            announce(result)
            keepAwakeWhileCounting()
            if result.outcome == .programCompleted {
                if liveActivityRef == ref {
                    // The status itself now reports `completed`, so later pushes keep the mark.
                    liveActivity.update(status: Actions.status(data, ref: ref))
                    lastLiveUpdate = Date()
                }
                if nightModePresented {
                    nightCompletionToken += 1
                } else {
                    completion = CompletionInfo(title: result.title, programID: ref.id)
                }
            }
            scheduleLiveActivityUpdate()
        case .failure(let error):
            if data.settings.haptics { haptics.warning() }
            show(error)
        }
    }

    func undo() {
        guard let ref = activeRef else { return }
        let now = Date()
        switch mutate({ d in try Actions.undo(&d, ref: ref, now: now) }) {
        case .success:
            if data.settings.haptics { haptics.undo() }
            scheduleLiveActivityUpdate()
        case .failure(let error):
            show(error)
        }
    }

    /// VoiceOver users hear milestones they cannot feel or see.
    private func announce(_ result: TapResult) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        let key: String?
        switch result.outcome {
        case .counted: key = nil
        case .intervalReached: key = "a11y.round"
        case .dailyGoalReached: key = "a11y.dailyGoalReached"
        case .goalReached: key = "a11y.goalReached"
        case .stepCompleted: key = "a11y.stepDone"
        case .programCompleted: key = "completion.title"
        }
        if let key { AccessibilityNotification.Announcement(t(key)).post() }
    }

    /// Keeps the screen on for two minutes after the last tap, so it does not lock mid-count.
    func keepAwakeWhileCounting() {
        guard data.settings.keepScreenOn else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        idleTask?.cancel()
        idleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled, !self.nightModePresented else { return }
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// Called at midnight / time-zone change so "today" values refresh while the app is open.
    func refreshForNewDay() {
        lastSeenDay = DayKey.key(Date())
        dayRefresh += 1
        reloadWidgetsSoon()
    }

    func canUndo(_ ref: ItemRef?) -> Bool {
        guard let ref else { return false }
        switch ref.kind {
        case .counter: return !(data.counter(ref.id)?.undoLog.isEmpty ?? true)
        case .program:
            guard let program = data.program(ref.id) else { return false }
            return program.session != nil || program.lastCompleted != nil
        }
    }

    func select(_ ref: ItemRef) {
        if let running = timerRef, running != ref { pauseTimer() }
        attempt { d in d.active = ref }
        tab = .home
    }

    // MARK: Counters

    func createCounter(title: String, initial: Int, goal: Int?, interval: Int?, dailyGoal: Int?, note: String) throws {
        guard data.activeCounters.count < Limits.activeCounters else { throw EngineError.counterLimit }
        let counter = try CounterEngine.create(title: title, initial: initial, goal: goal, interval: interval,
                                               dailyGoal: dailyGoal, note: note)
        try run { d in
            guard !d.counters.contains(where: { $0.id == counter.id }) else { return }
            guard d.activeCounters.count < Limits.activeCounters else { throw EngineError.counterLimit }
            d.counters.append(counter)
            d.active = .counter(counter.id)
        }
    }

    func updateCounter(id: UUID, title: String, goal: Int?, interval: Int?, dailyGoal: Int?, note: String) throws {
        let now = Date()
        try run { d in
            guard let i = d.counters.firstIndex(where: { $0.id == id }) else { throw EngineError.notFound }
            try CounterEngine.update(&d.counters[i], title: title, goal: goal, interval: interval,
                                     dailyGoal: dailyGoal, note: note, now: now)
        }
        resyncReminders()
    }

    func adjust(counterID: UUID, to value: Int) throws {
        let now = Date()
        try run { d in
            guard let i = d.counters.firstIndex(where: { $0.id == counterID }) else { throw EngineError.notFound }
            try CounterEngine.adjust(&d.counters[i], to: value, now: now)
        }
        scheduleLiveActivityUpdate()
    }

    // MARK: Programs

    func createProgram(title: String, steps: [StepDraft], note: String) throws {
        guard data.activePrograms.count < Limits.activePrograms else { throw EngineError.programLimit }
        let program = try ProgramEngine.create(title: title, steps: steps, note: note)
        try run { d in
            guard !d.programs.contains(where: { $0.id == program.id }) else { return }
            guard d.activePrograms.count < Limits.activePrograms else { throw EngineError.programLimit }
            d.programs.append(program)
            d.active = .program(program.id)
        }
    }

    func updateProgram(id: UUID, title: String, steps: [StepDraft], note: String) throws {
        let now = Date()
        try run { d in
            guard let i = d.programs.firstIndex(where: { $0.id == id }) else { throw EngineError.notFound }
            try ProgramEngine.update(&d.programs[i], title: title, steps: steps, note: note, now: now)
        }
        resyncReminders()
        scheduleLiveActivityUpdate()
    }

    func restartProgram(id: UUID) {
        let now = Date()
        attempt { d in
            guard let i = d.programs.firstIndex(where: { $0.id == id }) else { throw EngineError.notFound }
            ProgramEngine.restart(&d.programs[i], now: now)
        }
        scheduleLiveActivityUpdate()
    }

    // MARK: Organizing

    /// Color, symbol, plan and week/month goals of a counter or program.
    func updateExtras(_ ref: ItemRef, _ change: @escaping (inout ItemExtras) -> Void) {
        attempt { d in
            switch ref.kind {
            case .counter:
                guard let i = d.counters.firstIndex(where: { $0.id == ref.id }) else { throw EngineError.notFound }
                change(&d.counters[i].extras)
            case .program:
                guard let i = d.programs.firstIndex(where: { $0.id == ref.id }) else { throw EngineError.notFound }
                change(&d.programs[i].extras)
            }
        }
        resyncReminders()
    }

    /// Copies a program (steps, look and plan) without its history.
    func duplicateProgram(_ id: UUID) {
        guard let source = data.program(id) else { return }
        guard data.activePrograms.count < Limits.activePrograms else { show(EngineError.programLimit); return }
        let title = String(f("action.copyTitle", source.title).prefix(Limits.titleLength))
        do {
            var copy = try ProgramEngine.create(title: title, steps: source.steps.map { StepDraft(title: $0.title, target: $0.target) },
                                                note: source.note)
            copy.extras = source.extras
            copy.extras.sessions = []
            let made = copy
            try run { d in
                guard !d.programs.contains(where: { $0.id == made.id }) else { return }
                d.programs.append(made)
                d.active = .program(made.id)
            }
        } catch {
            show(error)
        }
    }

    /// Switches to the next or previous item in list order (swipe on the Count screen).
    func selectAdjacent(_ step: Int) {
        let list = rows()
        guard list.count > 1, let current = activeRef, let index = list.firstIndex(where: { $0.ref == current }) else { return }
        let next = list[(index + step + list.count) % list.count].ref
        if data.settings.haptics { haptics.undo() }
        select(next)
    }

    func togglePin(_ ref: ItemRef) {
        attempt { d in try Actions.togglePin(ref, in: &d) }
    }

    func archive(_ ref: ItemRef) {
        if timerRef == ref { pauseTimer() }
        let now = Date()
        if attempt({ d in try Actions.setArchived(true, ref: ref, in: &d, now: now) }) {
            if liveActivityRef == ref { endLiveActivity() }
            resyncReminders()
        }
    }

    func unarchive(_ ref: ItemRef) {
        let now = Date()
        attempt { d in try Actions.setArchived(false, ref: ref, in: &d, now: now) }
    }

    func delete(_ ref: ItemRef) {
        if timerRef == ref { timerRef = nil; timerStart = nil }
        // Permanent deletion: keep a copy of the file as it was, restorable from Settings.
        sync.flush()
        file.keepCopy(prefix: "before-delete")
        let now = Date()
        attempt { d in Actions.delete(ref, in: &d, now: now) }
        if liveActivityRef == ref { endLiveActivity() }
        resyncReminders()
    }

    // MARK: Reminders

    func reminder(for ref: ItemRef) -> Reminder? {
        data.reminders.first { $0.target == ref }
    }

    /// Returns true when saved.
    func saveReminder(_ reminder: Reminder) async -> Bool {
        if reminder.enabled {
            if await ReminderScheduler.requestAuthorization() == .denied {
                alert = AlertInfo(title: t("reminders.deniedTitle"), message: t("reminders.deniedMessage"),
                                  action: .openNotificationSettings)
                return false
            }
        }
        guard attempt({ d in try Actions.setReminder(reminder, in: &d) }) else { return false }
        resyncReminders()
        return true
    }

    /// Rebuilds pending notifications. Runs strictly one after another and always from the
    /// latest data, so an older run can never re-add a reminder a newer one removed.
    func resyncReminders() {
        let previous = reminderTask
        reminderTask = Task { @MainActor in
            await previous?.value
            await ReminderScheduler.resync(self.data, language: self.language)
        }
    }

    private func openFromNotification(_ raw: String) {
        if raw == "goals:" {
            tab = .items
            return
        }
        if raw.hasPrefix("summary:") {
            summaryPeriod = raw == "summary:month" ? .month : .week
            tab = .stats
            return
        }
        guard let ref = ItemRef(storageString: raw), data.isLive(ref) else { return }
        select(ref)
    }

    // MARK: Settings

    func setLanguage(_ value: AppLanguage?) {
        attempt { d in d.settings.language = value }
        resyncReminders()
        WidgetCenter.shared.reloadAllTimelines()
    }

    func setAppearance(_ value: AppAppearance) { attempt { d in d.settings.appearance = value } }
    func setHaptics(_ value: Bool) { attempt { d in d.settings.haptics = value } }
    func setKeepScreenOn(_ value: Bool) { attempt { d in d.settings.keepScreenOn = value } }
    func setNightShowDigits(_ value: Bool) { attempt { d in d.settings.nightShowDigits = value } }
    func setNightOpacity(_ value: Double) { attempt { d in d.settings.nightDigitsOpacity = min(1, max(0.1, value)) } }
    func setOneHandMode(_ value: Bool) { attempt { d in d.settings.oneHandMode = value } }
    func setNightTimeout(_ minutes: Int) { attempt { d in d.settings.nightTimeoutMinutes = min(240, max(0, minutes)) } }
    func setSmartReminders(_ value: Bool) {
        attempt { d in d.settings.smartReminders = value }
        resyncReminders()
    }
    func setSummaries(_ value: Bool) {
        attempt { d in d.settings.summaries = value }
        resyncReminders()
    }

    func completeOnboarding(with choice: StarterChoice?) {
        do {
            switch choice {
            case .freeCount?:
                try createCounter(title: t("starter.freeTitle"), initial: 0, goal: nil, interval: 33, dailyGoal: nil, note: "")
            case .goal100?:
                try createCounter(title: t("starter.goalTitle"), initial: 0, goal: 100, interval: nil, dailyGoal: nil, note: "")
            case .program?:
                let steps = [33, 33, 34].enumerated().map { StepDraft(title: f("starter.step", num($0.offset + 1)), target: $0.element) }
                try createProgram(title: t("starter.programTitle"), steps: steps, note: "")
            case nil:
                break
            }
        } catch {
            show(error)
        }
        attempt { d in d.onboardingDone = true }
    }

    // MARK: Stopwatch

    func startTimer() {
        guard let ref = activeRef else { return }
        if timerRef != nil { pauseTimer() }
        timerRef = ref
        timerStart = Date()
    }

    func pauseTimer(at date: Date = Date()) {
        guard let ref = timerRef, let start = timerStart else { return }
        timerRef = nil
        timerStart = nil
        let seconds = Int(date.timeIntervalSince(start))
        guard seconds > 0 else { return }
        attempt { d in Actions.record(seconds: seconds, ref: ref, in: &d, now: date) }
        if data.settings.healthMindful { HealthMindful.save(start: start, end: date) }
    }

    /// Turning Health on asks for permission first; denied permission leaves it off.
    func setHealthMindful(_ value: Bool) async {
        guard value else {
            attempt { d in d.settings.healthMindful = false }
            return
        }
        guard await HealthMindful.requestAccess() else {
            alert = AlertInfo(title: t("health.deniedTitle"), message: t("health.deniedMessage"))
            return
        }
        attempt { d in d.settings.healthMindful = true }
    }

    func elapsed(at date: Date) -> Int {
        guard let start = timerStart else { return 0 }
        return max(0, Int(date.timeIntervalSince(start)))
    }

    // MARK: Backup

    func makeBackupFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "ZIKR-backup-\(DayKey.key(Date())).json"
        let url = directory.appendingPathComponent(name)
        try DataFile.encode(data).write(to: url, options: .atomic)
        return url
    }

    func previewBackup(_ raw: Data) throws -> ZikrData {
        try Migration.decodeBackup(raw)
    }

    func restore(_ replacement: ZikrData) throws {
        pauseTimer()
        sync.flush()
        var next = replacement
        next.onboardingDone = true
        // For iCloud sync a restore is the newest edit: restored items win over older deletions,
        // and items the backup doesn't contain count as deleted now.
        let now = Date()
        for i in next.counters.indices { next.counters[i].updatedAt = now; next.deleted[ItemRef.counter(next.counters[i].id).storageString] = nil }
        for i in next.programs.indices { next.programs[i].updatedAt = now; next.deleted[ItemRef.program(next.programs[i].id).storageString] = nil }
        let kept = Set(next.counters.map { ItemRef.counter($0.id).storageString } + next.programs.map { ItemRef.program($0.id).storageString })
        for key in data.counters.map({ ItemRef.counter($0.id).storageString }) + data.programs.map({ ItemRef.program($0.id).storageString })
        where !kept.contains(key) {
            next.deleted[key] = now
        }
        try file.replace(with: next)
        // Commits still on their way to the main thread belong to the old data: ignore them.
        syncEpoch = sync.startNewEpoch()
        data = next
        inFlight = 0
        endLiveActivity()
        resyncReminders()
        WidgetCenter.shared.reloadAllTimelines()
    }

    func snapshots() -> [SnapshotInfo] { file.snapshots() }

    func restoreSnapshot(_ snapshot: SnapshotInfo) throws {
        let raw = try Data(contentsOf: snapshot.url)
        try restore(try Migration.decodeBackup(raw))
    }

    // MARK: Recovery

    /// Starts with empty data. The unreadable file is moved aside (never deleted).
    func startFresh() {
        file.quarantineCurrentFile()
        loadIssue = nil
        data = ZikrData()
        sync.setBlocked(false)
    }

    func recoverFromSnapshot(_ snapshot: SnapshotInfo) {
        do {
            let raw = try Data(contentsOf: snapshot.url)
            let restored = try Migration.decodeBackup(raw)
            loadIssue = nil
            sync.setBlocked(false)
            try restore(restored)
        } catch {
            show(error)
        }
    }

    // MARK: Live Activity

    func toggleLiveActivity() {
        guard let status = activeStatus else { return }
        if liveActivityRef == status.ref {
            endLiveActivity()
            return
        }
        guard liveActivity.isSupported else {
            alert = AlertInfo(title: t("live.title"), message: t("live.disabled"))
            return
        }
        do {
            try liveActivity.start(status: status, language: language)
            liveActivityRef = status.ref
        } catch {
            alert = AlertInfo(title: t("live.title"), message: t("live.failed"))
        }
    }

    func endLiveActivity() {
        liveActivity.endAll()
        liveActivityRef = nil
    }

    private func currentLiveRef() -> ItemRef? {
        liveActivity.currentItemID.flatMap(ItemRef.init(storageString:))
    }

    private func scheduleLiveActivityUpdate() {
        // While the app is on screen its own Live Activity is not visible: update on leaving instead.
        guard liveActivityRef != nil, UIApplication.shared.applicationState != .active else { return }
        let elapsed = Date().timeIntervalSince(lastLiveUpdate)
        if elapsed >= 1 {
            pushLiveActivity()
        } else if !liveUpdateScheduled {
            liveUpdateScheduled = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1 - elapsed))
                self.liveUpdateScheduled = false
                self.pushLiveActivity()
            }
        }
    }

    private func pushLiveActivity() {
        lastLiveUpdate = Date()
        guard let ref = liveActivityRef else { return }
        liveActivity.update(status: Actions.status(data, ref: ref))
    }

    // MARK: Widgets

    private func reloadWidgetsSoon() {
        let elapsed = Date().timeIntervalSince(lastWidgetReload)
        if elapsed >= 2 {
            lastWidgetReload = Date()
            WidgetCenter.shared.reloadAllTimelines()
        } else if !widgetReloadScheduled {
            widgetReloadScheduled = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                self.widgetReloadScheduled = false
                self.lastWidgetReload = Date()
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }
}
