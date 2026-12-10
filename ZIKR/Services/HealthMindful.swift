import Foundation
import HealthKit

/// Writes stopwatch sessions to Apple Health as Mindful Minutes. Write-only: the app never reads
/// health data, and nothing leaves the device.
enum HealthMindful {
    private static let store = HKHealthStore()
    private static var mindful: HKCategoryType { HKCategoryType(.mindfulSession) }

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Asks once; returns whether writing is allowed.
    static func requestAccess() async -> Bool {
        guard isAvailable else { return false }
        do {
            try await store.requestAuthorization(toShare: [mindful], read: [])
        } catch {
            return false
        }
        return store.authorizationStatus(for: mindful) == .sharingAuthorized
    }

    static func save(start: Date, end: Date) {
        guard isAvailable, end.timeIntervalSince(start) >= 60,
              store.authorizationStatus(for: mindful) == .sharingAuthorized else { return }
        let sample = HKCategorySample(type: mindful, value: HKCategoryValue.notApplicable.rawValue, start: start, end: end)
        store.save(sample) { _, _ in }
    }
}
