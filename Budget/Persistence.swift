import CloudKit
import CoreData
import Foundation
import os

/// Core Data stack synced through iCloud, with a private store (a household
/// you created) and a shared store (a household someone shared with you).
/// Same setup as the To-Do app.
final class Persistence {
    #if DEBUG
    static let shared = Persistence(inMemory: UserDefaults.standard.bool(forKey: "seedDemo"))
    #else
    static let shared = Persistence()
    #endif

    let container: NSPersistentCloudKitContainer
    private(set) var privateStore: NSPersistentStore?
    private(set) var sharedStore: NSPersistentStore?
    let cloudContainerID: String
    let inMemory: Bool
    private let log = Logger(subsystem: "budget", category: "persistence")

    var viewContext: NSManagedObjectContext { container.viewContext }
    var ckContainer: CKContainer { CKContainer(identifier: cloudContainerID) }

    init(inMemory: Bool = false) {
        self.inMemory = inMemory
        cloudContainerID = (Bundle.main.object(forInfoDictionaryKey: "CloudKitContainerID") as? String)
            .flatMap { $0.contains("$(") ? nil : $0 } ?? "iCloud.com.mikemadden.budget"

        container = NSPersistentCloudKitContainer(name: "Budget", managedObjectModel: ManagedModel.shared)

        let baseURL = NSPersistentContainer.defaultDirectoryURL()
        let privateDesc = NSPersistentStoreDescription(url: baseURL.appendingPathComponent("budget-private.sqlite"))
        let sharedDesc = NSPersistentStoreDescription(url: baseURL.appendingPathComponent("budget-shared.sqlite"))

        for desc in [privateDesc, sharedDesc] {
            desc.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            desc.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        }

        let privateOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: cloudContainerID)
        privateOptions.databaseScope = .private
        privateDesc.cloudKitContainerOptions = privateOptions

        let sharedOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: cloudContainerID)
        sharedOptions.databaseScope = .shared
        sharedDesc.cloudKitContainerOptions = sharedOptions

        if inMemory {
            let tmp = FileManager.default.temporaryDirectory
            for (desc, name) in [(privateDesc, "demo-private"), (sharedDesc, "demo-shared")] {
                let url = tmp.appendingPathComponent("\(name).sqlite")
                for suffix in ["", "-wal", "-shm"] {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
                }
                desc.url = url
                desc.cloudKitContainerOptions = nil
            }
        }

        container.persistentStoreDescriptions = [privateDesc, sharedDesc]
        container.loadPersistentStores { [log] _, error in
            if let error { log.error("Store failed to load: \(error.localizedDescription)") }
        }

        for store in container.persistentStoreCoordinator.persistentStores {
            let name = store.url?.lastPathComponent ?? ""
            if name.hasSuffix("private.sqlite") { privateStore = store }
            if name.hasSuffix("shared.sqlite") { sharedStore = store }
        }

        container.viewContext.automaticallyMergesChangesFromParent = true
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        container.viewContext.transactionAuthor = "app"

        #if DEBUG
        if !inMemory, ProcessInfo.processInfo.environment["INIT_CLOUDKIT_SCHEMA"] == "1" {
            do {
                try container.initializeCloudKitSchema(options: [])
                log.info("CloudKit schema initialized")
            } catch {
                log.error("initializeCloudKitSchema failed: \(error.localizedDescription)")
            }
        }
        #endif
    }

    func save() {
        let ctx = viewContext
        guard ctx.hasChanges else { return }
        do { try ctx.save() } catch {
            log.error("Save failed: \(error.localizedDescription)")
            ctx.rollback()
        }
    }

    func newBackgroundContext() -> NSManagedObjectContext {
        let ctx = container.newBackgroundContext()
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        ctx.transactionAuthor = "sync"
        return ctx
    }

    // MARK: Household

    /// The household this device works with: one shared with you wins over
    /// one of your own, so Mindy's devices use Mike's.
    func currentHousehold(in ctx: NSManagedObjectContext) -> Household? {
        let req = NSFetchRequest<Household>(entityName: "Household")
        req.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let all = (try? ctx.fetch(req)) ?? []
        if let shared = all.first(where: { isInSharedStore($0) }) { return shared }
        return all.first
    }

    /// Puts a newly inserted object in the same store as its household.
    func assign(_ object: NSManagedObject, to household: Household, in ctx: NSManagedObjectContext) {
        if object.objectID.isTemporaryID, let store = household.objectID.persistentStore {
            ctx.assign(object, to: store)
        }
    }

    func isInSharedStore(_ object: NSManagedObject) -> Bool {
        guard let sharedStore else { return false }
        return object.objectID.persistentStore == sharedStore
    }

    // MARK: Sharing

    func existingShare(for household: Household) -> CKShare? {
        existingShare(id: household.objectID)
    }

    func existingShare(id: NSManagedObjectID) -> CKShare? {
        guard !id.isTemporaryID else { return nil }
        return (try? container.fetchShares(matching: [id]))?[id]
    }

    enum ShareProblem: LocalizedError {
        case notUploaded, noLink
        var errorDescription: String? {
            switch self {
            case .notUploaded: return "The household hasn't finished uploading to iCloud yet. Try again in a minute or two."
            case .noLink: return "iCloud created the share but didn't return a link. Try again."
            }
        }
    }

    /// Creates (or returns) the household's share. All the Core Data and
    /// CloudKit work runs off the main thread: sharing moves every object in
    /// the household into a new zone, which holds the store busy, and doing
    /// that from the main thread froze the app.
    func share(_ household: Household) async throws -> CKShare {
        let id = household.objectID
        let title = household.name ?? "Budget"
        return try await Task.detached(priority: .userInitiated) { [self] in
            if let share = existingShare(id: id), share.url != nil { return share }
            let deadline = Date().addingTimeInterval(120)
            while container.record(for: id) == nil {
                if Date() > deadline { throw ShareProblem.notUploaded }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            let ctx = newBackgroundContext()
            let object: NSManagedObject = try await ctx.perform { try ctx.existingObject(with: id) }
            let (_, share, _) = try await container.share([object], to: nil)
            share[CKShare.SystemFieldKey.title] = title as CKRecordValue
            if share.url == nil {
                for _ in 0..<5 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if let fresh = existingShare(id: id), fresh.url != nil { return fresh }
                }
                throw ShareProblem.noLink
            }
            return share
        }.value
    }

    func accept(_ metadata: CKShare.Metadata) {
        guard let sharedStore else { return }
        container.acceptShareInvitations(from: [metadata], into: sharedStore) { [log] _, error in
            if let error { log.error("Accepting share failed: \(error.localizedDescription)") }
        }
    }

    func persistUpdatedShare(_ share: CKShare) {
        guard let store = privateStore else { return }
        container.persistUpdatedShare(share, in: store) { [log] _, error in
            if let error { log.error("Persisting share failed: \(error.localizedDescription)") }
        }
    }

    /// Who the household is shared with. Call off the main thread.
    func participantSummary(id: NSManagedObjectID) -> String? {
        guard let share = existingShare(id: id) else { return nil }
        let others = share.participants.filter { $0 != share.currentUserParticipant }
        let names = others.compactMap { p -> String? in
            if let c = p.userIdentity.nameComponents {
                return PersonNameComponentsFormatter.localizedString(from: c, style: .short)
            }
            return p.userIdentity.lookupInfo?.emailAddress
        }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }
}
