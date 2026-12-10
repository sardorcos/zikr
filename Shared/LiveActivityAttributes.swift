import Foundation
import ActivityKit

/// Lock Screen / Dynamic Island counting session.
struct ZikrActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var value: Int
        var target: Int?
        var today: Int
        var stepPosition: String?
        var stepTitle: String?
        var completed: Bool
    }

    /// `ItemRef.storageString` of the item being counted.
    var itemID: String
    /// Localized labels captured when the activity starts (widgets cannot read app settings fast enough).
    var todayLabel: String
    var addLabel: String
    var doneLabel: String
}

extension ZikrActivityAttributes.ContentState {
    init(status: ItemStatus, completed: Bool? = nil) {
        self.init(title: status.title, value: status.value, target: status.target, today: status.today,
                  stepPosition: status.stepPosition, stepTitle: status.stepTitle,
                  completed: completed ?? status.completed)
    }
}

/// Pushes the current file state into running Live Activities. Only works in the app process.
enum LiveActivitySync {
    /// `milestone`: when a round, step, goal or program was just reached from outside the app
    /// (Lock Screen, widget, Action button), the update also lights the screen and plays a sound so
    /// the person counting without looking notices it.
    static func refresh(milestone: TapOutcome? = nil, ref milestoneRef: ItemRef? = nil) async {
        guard !RuntimeInfo.isAppExtension else { return }
        let activities = Activity<ZikrActivityAttributes>.activities
        guard !activities.isEmpty, let data = DataFile.shared.peek() else { return }
        for activity in activities {
            guard let ref = ItemRef(storageString: activity.attributes.itemID),
                  data.isLive(ref), let status = Actions.status(data, ref: ref) else {
                await activity.end(nil, dismissalPolicy: .immediate)
                continue
            }
            let state = ZikrActivityAttributes.ContentState(status: status)
            if let milestone, milestone != .counted, milestoneRef == nil || milestoneRef == ref,
               let text = MilestoneText.alert(milestone, data: data, ref: ref) {
                let alert = AlertConfiguration(title: "\(text.title)", body: "\(text.body)", sound: .default)
                await activity.update(ActivityContent(state: state, staleDate: nil), alertConfiguration: alert)
            } else {
                await activity.update(ActivityContent(state: state, staleDate: nil))
            }
        }
    }
}

/// Short texts for milestones reached without looking at the screen (Live Activity alerts, Siri and
/// Action button replies), in the app's language.
enum MilestoneText {
    static func language(_ data: ZikrData?) -> AppLanguage { data?.settings.language ?? .preferred() }

    static func alert(_ outcome: TapOutcome, data: ZikrData, ref: ItemRef) -> (title: String, body: String)? {
        let lang = language(data)
        let title = data.title(of: ref) ?? "ZIKR"
        switch outcome {
        case .counted: return nil
        case .intervalReached: return (title, L10n.t("milestone.round", lang))
        case .dailyGoalReached: return (title, L10n.t("milestone.dailyGoal", lang))
        case .goalReached: return (title, L10n.t("milestone.goal", lang))
        case .programCompleted: return (title, L10n.t("milestone.programDone", lang))
        case .stepCompleted:
            let next = Actions.status(data, ref: ref)?.stepTitle ?? ""
            return (title, L10n.format("milestone.stepDone", lang, [next]))
        }
    }

    /// Reply for Siri / the Action button after a tap.
    static func reply(_ result: TapResult, ref: ItemRef?) -> String {
        let data = DataFile.shared.peek()
        let lang = language(data)
        let number = L10n.number(result.value, lang)
        if let data, let ref = ref ?? Actions.resolvedActive(data),
           let text = alert(result.outcome, data: data, ref: ref) {
            return "\(text.title): \(text.body)"
        }
        if let data, let status = Actions.status(data, ref: ref), let step = status.stepTitle, let position = status.stepPosition {
            return "\(result.title) · \(position) \(step): \(number)"
        }
        return "\(result.title): \(number)"
    }
}
