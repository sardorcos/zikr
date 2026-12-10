import CloudKit
import Foundation

/// iCloud sync through the person's *private* CloudKit database: one record holds the compressed
/// data file. Devices merge on download (`DataMerge`) and upload with a conflict check, so
/// two devices editing at once never overwrite each other. Nothing reaches the developer:
/// private databases are readable only by the person's own Apple Account.
@MainActor
final class CloudSync {
    enum Status: Equatable {
        case off
        case syncing
        case synced(Date)
        case noAccount
        case failed(String)
    }

    static let shared = CloudSync()

    static var containerID: String {
        "iCloud." + (Bundle.main.bundleIdentifier ?? "com.example.zikr")
    }

    private lazy var container = CKContainer(identifier: Self.containerID)
    private var database: CKDatabase { container.privateCloudDatabase }
    private let recordID = CKRecord.ID(recordName: "zikr-data")
    private let recordType = "ZikrBackup"
    private let deviceID: String = {
        let key = "zikr.cloud.device"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()
    private var running = false

    private(set) var status: Status = .off {
        didSet { onStatus?(status) }
    }
    var onStatus: (@MainActor (Status) -> Void)?

    /// One round: download, let the caller merge it into the live data, then upload the result.
    /// `merge` applies the remote data to the store and returns the data to upload.
    func sync(merge: @escaping @MainActor (ZikrData?) -> ZikrData?) async {
        guard !running else { return }
        running = true
        defer { running = false }
        status = .syncing
        do {
            guard try await container.accountStatus() == .available else {
                status = .noAccount
                return
            }
            for _ in 0..<3 {
                let (record, remote) = try await fetch()
                guard let merged = merge(remote) else { status = .off; return }
                if let remote, DataMerge.syncedEqual(remote, merged) {
                    status = .synced(Date())
                    return
                }
                do {
                    try await upload(merged, over: record)
                    status = .synced(Date())
                    return
                } catch let error as CKError where error.code == .serverRecordChanged {
                    continue // another device uploaded meanwhile: merge again
                }
            }
            status = .failed("conflict")
        } catch {
            status = .failed((error as NSError).localizedDescription)
        }
    }

    struct UnreadableRemote: Error {}

    private func fetch() async throws -> (CKRecord?, ZikrData?) {
        do {
            let record = try await database.record(for: recordID)
            guard let asset = record["payload"] as? CKAsset, let url = asset.fileURL,
                  let compressed = try? Data(contentsOf: url),
                  let raw = try? (compressed as NSData).decompressed(using: .zlib) as Data,
                  let data = try? Migration.decodeBackup(raw) else {
                // A copy exists but can't be read (e.g. written by a newer app version): never overwrite it.
                throw UnreadableRemote()
            }
            return (record, data)
        } catch let error as CKError where error.code == .unknownItem {
            return (nil, nil)
        }
    }

    private func upload(_ data: ZikrData, over existing: CKRecord?) async throws {
        let raw = try DataFile.encode(data)
        let compressed = try (raw as NSData).compressed(using: .zlib) as Data
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("zikr-cloud-\(UUID().uuidString).bin")
        try compressed.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        let record = existing ?? CKRecord(recordType: recordType, recordID: recordID)
        record["payload"] = CKAsset(fileURL: file)
        record["modifiedAt"] = Date() as NSDate
        record["deviceID"] = deviceID as NSString
        let results = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged)
        if let result = results.saveResults[recordID], case .failure(let error) = result { throw error }
    }

    /// Removes the copy from iCloud (when the person turns sync off and asks to delete it).
    func deleteRemote() async {
        _ = try? await database.modifyRecords(saving: [], deleting: [recordID])
        status = .off
    }
}
