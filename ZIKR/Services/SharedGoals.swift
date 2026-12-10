import CloudKit
import Foundation
import Observation

/// A goal several people count toward together (family, friends), shared by a link.
/// Built on CloudKit sharing: each goal is its own record zone in the creator's private database,
/// shared as a whole with "anyone with the link can contribute". Participants add `Contribution`
/// records; the total is the sum. No names, chats or profiles — only the goal and the numbers.
struct SharedGoal: Identifiable, Equatable, Codable {
    var zoneName: String
    var ownerName: String
    var isOwner: Bool
    var title: String
    var target: Int
    var total: Int
    var participants: Int
    var id: String { zoneName + "|" + ownerName }
    var fraction: Double { min(1, Double(total) / Double(max(1, target))) }
    var done: Bool { total >= target }
}

@Observable
@MainActor
final class SharedGoalsStore {
    static let shared = SharedGoalsStore()
    static let zonePrefix = "goal-"

    private(set) var goals: [SharedGoal] = []
    private(set) var loading = false
    private(set) var lastError: String?
    /// Taps not yet uploaded, per goal ID (sent in small batches as one Contribution each).
    private(set) var pending: [String: Int] = [:]
    /// What this device contributed, per goal ID (kept locally; the cloud stores no names).
    private(set) var mine: [String: Int] = [:]

    @ObservationIgnored private lazy var container = CKContainer(identifier: CloudSync.containerID)
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private let cacheKey = "zikr.sharedGoals"
    @ObservationIgnored private let mineKey = "zikr.sharedGoals.mine"
    @ObservationIgnored private let pendingKey = "zikr.sharedGoals.pending"
    @ObservationIgnored private var flushing = false

    private init() {
        if let raw = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode([SharedGoal].self, from: raw) {
            goals = cached
        }
        mine = UserDefaults.standard.dictionary(forKey: mineKey) as? [String: Int] ?? [:]
        pending = UserDefaults.standard.dictionary(forKey: pendingKey) as? [String: Int] ?? [:]
    }

    private func savePending() { UserDefaults.standard.set(pending, forKey: pendingKey) }

    // MARK: Reading

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            guard try await container.accountStatus() == .available else {
                lastError = "account"
                return
            }
            var result: [SharedGoal] = []
            let owned = try await container.privateCloudDatabase.allRecordZones()
                .filter { $0.zoneID.zoneName.hasPrefix(Self.zonePrefix) }
            for zone in owned {
                if let goal = try? await load(zone.zoneID, in: container.privateCloudDatabase, isOwner: true) { result.append(goal) }
            }
            let joined = try await container.sharedCloudDatabase.allRecordZones()
                .filter { $0.zoneID.zoneName.hasPrefix(Self.zonePrefix) }
            for zone in joined {
                if let goal = try? await load(zone.zoneID, in: container.sharedCloudDatabase, isOwner: false) { result.append(goal) }
            }
            // Taps not uploaded yet stay visible in the totals.
            goals = result.map { goal in
                var g = goal
                g.total += pending[goal.id] ?? 0
                return g
            }.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
            lastError = nil
            if let raw = try? JSONEncoder().encode(goals) { UserDefaults.standard.set(raw, forKey: cacheKey) }
        } catch {
            lastError = (error as NSError).localizedDescription
        }
    }

    private func load(_ zoneID: CKRecordZone.ID, in database: CKDatabase, isOwner: Bool) async throws -> SharedGoal? {
        var title = ""
        var target = 0
        var total = 0
        var creators = Set<String>()
        var token: CKServerChangeToken?
        var more = true
        while more {
            let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
            for (_, result) in changes.modificationResultsByID {
                guard case .success(let modification) = result else { continue }
                let record = modification.record
                switch record.recordType {
                case "Goal":
                    title = record["title"] as? String ?? ""
                    target = (record["target"] as? Int) ?? 0
                case "Contribution":
                    total += (record["amount"] as? Int) ?? 0
                    if let creator = record.creatorUserRecordID?.recordName { creators.insert(creator) }
                default:
                    break
                }
            }
            token = changes.changeToken
            more = changes.moreComing
        }
        guard target > 0 else { return nil }
        return SharedGoal(zoneName: zoneID.zoneName, ownerName: zoneID.ownerName, isOwner: isOwner, title: title,
                          target: target, total: total, participants: max(1, creators.count))
    }

    // MARK: Creating and joining

    /// Creates a goal and returns the link to share.
    func create(title: String, target: Int) async throws -> URL {
        let zoneID = CKRecordZone.ID(zoneName: Self.zonePrefix + UUID().uuidString, ownerName: CKCurrentUserDefaultName)
        let database = container.privateCloudDatabase
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        let goal = CKRecord(recordType: "Goal", recordID: CKRecord.ID(recordName: "goal", zoneID: zoneID))
        goal["title"] = title as NSString
        goal["target"] = target as NSNumber
        goal["createdAt"] = Date() as NSDate
        let share = CKShare(recordZoneID: zoneID)
        share[CKShare.SystemFieldKey.title] = title as NSString
        share.publicPermission = .readWrite
        let results = try await database.modifyRecords(saving: [goal, share], deleting: [])
        for (_, result) in results.saveResults { if case .failure(let error) = result { throw error } }
        // The server fills in the link on the saved share.
        var savedURL: URL?
        if case .success(let saved)? = results.saveResults[share.recordID] { savedURL = (saved as? CKShare)?.url }
        guard let url = savedURL ?? share.url else { throw CKError(.internalError) }
        await refresh()
        return url
    }

    /// The share link of a goal (owner or participant can pass it on).
    func link(for goal: SharedGoal) async throws -> URL? {
        let zoneID = CKRecordZone.ID(zoneName: goal.zoneName, ownerName: goal.ownerName)
        let database = goal.isOwner ? container.privateCloudDatabase : container.sharedCloudDatabase
        let record = try await database.record(for: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID))
        return (record as? CKShare)?.url
    }

    /// Called when someone opens a goal link.
    func accept(_ metadata: CKShare.Metadata) async {
        do {
            _ = try await container.accept(metadata)
            await refresh()
        } catch {
            lastError = (error as NSError).localizedDescription
        }
    }

    /// Owner: deletes the goal for everyone. Participant: leaves it.
    func remove(_ goal: SharedGoal) async {
        let zoneID = CKRecordZone.ID(zoneName: goal.zoneName, ownerName: goal.ownerName)
        let database = goal.isOwner ? container.privateCloudDatabase : container.sharedCloudDatabase
        _ = try? await database.modifyRecordZones(saving: [], deleting: [zoneID])
        goals.removeAll { $0.id == goal.id }
        pending[goal.id] = nil
        if let raw = try? JSONEncoder().encode(goals) { UserDefaults.standard.set(raw, forKey: cacheKey) }
    }

    // MARK: Counting

    func add(_ amount: Int, to goal: SharedGoal) {
        pending[goal.id, default: 0] += amount
        savePending()
        mine[goal.id, default: 0] += amount
        UserDefaults.standard.set(mine, forKey: mineKey)
        if let i = goals.firstIndex(where: { $0.id == goal.id }) { goals[i].total += amount }
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    /// Sends pending taps as one Contribution per goal. Kept if the upload fails.
    func flush() async {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        for (goalID, amount) in pending where amount != 0 {
            guard let goal = goals.first(where: { $0.id == goalID }) else { continue }
            let zoneID = CKRecordZone.ID(zoneName: goal.zoneName, ownerName: goal.ownerName)
            let database = goal.isOwner ? container.privateCloudDatabase : container.sharedCloudDatabase
            let record = CKRecord(recordType: "Contribution", recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zoneID))
            record["amount"] = amount as NSNumber
            record["at"] = Date() as NSDate
            // Taken out before the upload so a concurrent tap is never sent twice; put back on failure.
            pending[goalID, default: 0] -= amount
            savePending()
            do {
                let results = try await database.modifyRecords(saving: [record], deleting: [])
                if case .failure(_)? = results.saveResults[record.recordID] {
                    pending[goalID, default: 0] += amount
                    savePending()
                }
            } catch {
                pending[goalID, default: 0] += amount
                savePending()
                lastError = (error as NSError).localizedDescription
            }
        }
    }
}
