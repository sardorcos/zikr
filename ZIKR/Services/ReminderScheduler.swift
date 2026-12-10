import Foundation
import UserNotifications

/// Keeps pending local notifications in sync with the reminders stored in the data file.
/// Always rebuilds the full set, so archived/deleted items, restored backups and language
/// changes can never leave stale notifications behind.
///
/// 1.1: reminders are one-shot notifications for the next 7 days (instead of repeating ones), so a
/// day whose goal is already met can be skipped ("smart reminders"); each has a "in 30 minutes"
/// action. Weekly and monthly summary notifications open the summary in the app.
enum ReminderScheduler {
    static let prefix = "zikr-reminder-"
    static let category = "zikr.reminder"
    static let snoozeAction = "zikr.snooze"
    static let summaryKey = "summary"

    enum Authorization { case granted, denied }

    /// Registers the notification category with the snooze button. Call once at launch.
    static func registerCategories(language: AppLanguage) {
        let snooze = UNNotificationAction(identifier: snoozeAction, title: L10n.t("reminders.snooze", language), options: [])
        let category = UNNotificationCategory(identifier: category, actions: [snooze], intentIdentifiers: [], options: [])
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    static func requestAuthorization() async -> Authorization {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return .granted
        case .denied:
            return .denied
        default:
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            return granted ? .granted : .denied
        }
    }

    static func resync(_ data: ZikrData, language: AppLanguage, now: Date = Date()) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        // Snoozed copies ("in 30 minutes") stay until they fire.
        let ours = pending.map(\.identifier).filter { $0.hasPrefix(prefix) && !$0.contains("-snooze-") }
        center.removePendingNotificationRequests(withIdentifiers: ours)

        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        registerCategories(language: language)
        let calendar = Calendar.current
        let today = DayKey.key(now)

        for reminder in data.reminders where reminder.enabled && data.isLive(reminder.target) {
            guard let title = data.title(of: reminder.target) else { continue }
            for offset in 0..<7 {
                guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)),
                      reminder.weekdays.contains(calendar.component(.weekday, from: day)),
                      let fire = calendar.date(bySettingHour: reminder.hour, minute: reminder.minute, second: 0, of: day),
                      fire > now else { continue }
                // Smart reminders: nothing to remind about if today's work is already done.
                if offset == 0, data.settings.smartReminders, Insights.isDayDone(data, reminder.target, day: today) { continue }
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = L10n.t("reminder.body", language)
                content.sound = .default
                content.userInfo = ["ref": reminder.target.storageString]
                content.threadIdentifier = reminder.target.storageString
                content.categoryIdentifier = category
                let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
                let request = UNNotificationRequest(identifier: "\(prefix)\(reminder.id.uuidString)-\(offset)",
                                                    content: content,
                                                    trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
                try? await center.add(request)
            }
        }

        guard data.settings.summaries, data.onboardingDone else { return }
        // Weekly summary: Mondays 09:41. Monthly summary: the 1st, 10:11. Opening one shows the summary.
        let weekly = UNMutableNotificationContent()
        weekly.title = L10n.t("summary.weekTitle", language)
        weekly.body = L10n.t("summary.weekBody", language)
        weekly.userInfo = [summaryKey: "week"]
        try? await center.add(UNNotificationRequest(
            identifier: "\(prefix)summary-week", content: weekly,
            trigger: UNCalendarNotificationTrigger(dateMatching: DateComponents(hour: 9, minute: 41, weekday: 2), repeats: true)))
        let monthly = UNMutableNotificationContent()
        monthly.title = L10n.t("summary.monthTitle", language)
        monthly.body = L10n.t("summary.monthBody", language)
        monthly.userInfo = [summaryKey: "month"]
        try? await center.add(UNNotificationRequest(
            identifier: "\(prefix)summary-month", content: monthly,
            trigger: UNCalendarNotificationTrigger(dateMatching: DateComponents(day: 1, hour: 10, minute: 11), repeats: true)))
    }

    /// "In 30 minutes": repeats the tapped reminder once.
    static func snooze(_ original: UNNotificationContent) async {
        guard let content = original.mutableCopy() as? UNMutableNotificationContent else { return }
        let request = UNNotificationRequest(identifier: "\(prefix)snooze-\(UUID().uuidString)", content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 30 * 60, repeats: false))
        try? await UNUserNotificationCenter.current().add(request)
    }
}
