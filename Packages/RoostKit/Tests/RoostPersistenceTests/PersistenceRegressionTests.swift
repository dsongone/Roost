import CryptoKit
import Dispatch
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftData
import Synchronization
import Testing

@testable import RoostPersistence

private final class AsyncBlockingBarrier: Sendable {
  private struct State: Sendable {
    var entered = false
    var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    var released = false
  }
  private let state = Mutex(State())
  private let releaseSemaphore = DispatchSemaphore(value: 0)

  func enterAndBlockUntilReleased() {
    let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
      s.entered = true
      let list = s.enteredWaiters
      s.enteredWaiters.removeAll()
      return list
    }
    for waiter in waiters { waiter.resume() }
    releaseSemaphore.wait()
  }

  func waitUntilEntered() async {
    await withCheckedContinuation { continuation in
      let alreadyEntered = state.withLock { s -> Bool in
        if s.entered { return true }
        s.enteredWaiters.append(continuation)
        return false
      }
      if alreadyEntered { continuation.resume() }
    }
  }

  func release() {
    let shouldSignal = state.withLock { s -> Bool in
      guard !s.released else { return false }
      s.released = true
      return true
    }
    if shouldSignal { releaseSemaphore.signal() }
  }
}

private enum RegressionTestError: Error, Sendable, Equatable {
  case injectedSnapshotFailure
}

struct PersistenceRegressionTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-persist-reg-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func metadata(_ id: String, context: UUID = UUID(), generation: UInt64 = 1)
    -> AccountMetadata
  {
    let account = AccountID(userID: id)
    return AccountMetadata(
      registration: AccountRegistration(id: account, loginContextID: context, displayName: id),
      credential: CredentialRef(
        account: AccountRef(id: account, sessionGeneration: generation), audience: .xWeb,
        mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1))
  }

  private func install(_ value: AccountMetadata, into store: PersistenceActor) async throws {
    try await store.beginLogin(
      account: value.registration.id, contextID: value.registration.loginContextID)
    try await store.installLogin(value)
    try await store.commitLogin(contextID: value.registration.loginContextID)
    try await store.finishLoginCleanup(contextID: value.registration.loginContextID)
  }

  private func uuidBytes(_ id: UUID) -> Data {
    let u = id.uuid
    return Data([
      u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7,
      u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15,
    ])
  }

  /// Each update of the app gives its data a container of a new name; the paths of the old ones
  /// leave the manifest at the next registration, and what still exists or is elsewhere stays.
  @Test func rootsOfContainersThatAreGoneLeaveTheManifest() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let containers = dir.appendingPathComponent("Containers/Data/Application", isDirectory: true)
    func support(_ id: UUID) -> URL {
      containers.appendingPathComponent(id.uuidString + "/Library/Roost", isDirectory: true)
    }
    let (current, kept, gone) = (UUID(), UUID(), UUID())
    for id in [current, kept] {
      try FileManager.default.createDirectory(at: support(id), withIntermediateDirectories: true)
    }
    let elsewhere = dir.appendingPathComponent("missing-elsewhere", isDirectory: true)
    let manifest = dir.appendingPathComponent("roots.json")
    let old = [support(kept), support(gone), elsewhere].map(\.path)
    let token = UUID()
    let stored: [String: Any] = [
      "receiptRoots": old, "cacheRoots": old, "committedTokens": [token.uuidString],
    ]
    try JSONSerialization.data(withJSONObject: stored).write(to: manifest)

    let root = try ApplicationSupportRoot.temporaryForTesting(support(current))
    for _ in 0..<2 {
      try AdditionalRootManifest.registerTransactional(
        receiptRoot: root, cacheRoot: support(current),
        durableReceipts: DurableAccountReceipts(root: root),
        serviceManifestURL: manifest, serviceAllowTemporaryForTesting: true)
      let loaded = try AdditionalRootManifest.loadServiceRootsStrict(
        manifestURL: manifest, allowTemporaryForTesting: true)
      let names = Set(loaded.receiptRoots.map(\.url.path))
      #expect(names.count == 3 && loaded.cacheRoots.count == 3)
      #expect(!names.contains { $0.contains(gone.uuidString) })
      #expect(names.contains { $0.contains(kept.uuidString) })
    }
    // A write interrupted before this version is still recognised by its token.
    #expect(try String(contentsOf: manifest, encoding: .utf8).contains(token.uuidString))
  }

  // MARK: - P01-01: ListBannerFiles removal across roots, restart, fencing & symlink safety

  @Test func listBannerRemovalClearsTemporaryFilesAcrossRootsAndAfterRestart() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let primaryRoot = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("primary", isDirectory: true))
    let extraRoot = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("extra", isDirectory: true))
    try FileManager.default.createDirectory(at: primaryRoot.url, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: extraRoot.url, withIntermediateDirectories: true)

    let ownerA = AccountRef(id: AccountID(userID: "banner-a"), sessionGeneration: 1)
    let ownerB = AccountRef(id: AccountID(userID: "banner-b"), sessionGeneration: 1)

    let receipts = DurableAccountReceipts(root: primaryRoot)
    try AdditionalRootManifest.registerTransactional(
      receiptRoot: extraRoot, cacheRoot: dir, durableReceipts: receipts,
      serviceManifestURL: nil, serviceAllowTemporaryForTesting: true)
    receipts.synchronize([ownerA, ownerB], revision: 1)

    let primaryJournal = ListBannerJournal(root: primaryRoot, fence: receipts)
    let extraJournal = ListBannerJournal(root: extraRoot, fence: receipts)
    try primaryJournal.synchronize([ownerA, ownerB])
    try extraJournal.synchronize([ownerA, ownerB])

    let payload = Data("synthetic-multipart-body".utf8)
    let sha = SHA256.hash(data: payload).lowercaseHex

    let receiptA1 = ListBannerReceipt(listID: "list-1", action: .set)
    try primaryJournal.claim(receiptA1, owner: ownerA)
    let stagedA1 = try primaryJournal.stageTemporary(
      payload, temporary: .init(name: UUID(), sha256: sha), receipt: receiptA1, owner: ownerA)

    let receiptA2 = ListBannerReceipt(listID: "list-2", action: .set)
    try extraJournal.claim(receiptA2, owner: ownerA)
    let stagedA2 = try extraJournal.stageTemporary(
      payload, temporary: .init(name: UUID(), sha256: sha), receipt: receiptA2, owner: ownerA)

    let receiptB1 = ListBannerReceipt(listID: "list-3", action: .set)
    try primaryJournal.claim(receiptB1, owner: ownerB)
    let stagedB1 = try primaryJournal.stageTemporary(
      payload, temporary: .init(name: UUID(), sha256: sha), receipt: receiptB1, owner: ownerB)

    let receiptB2 = ListBannerReceipt(listID: "list-4", action: .set)
    try extraJournal.claim(receiptB2, owner: ownerB)
    let stagedB2 = try extraJournal.stageTemporary(
      payload, temporary: .init(name: UUID(), sha256: sha), receipt: receiptB2, owner: ownerB)

    #expect(FileManager.default.fileExists(atPath: stagedA1.url.path))
    #expect(FileManager.default.fileExists(atPath: stagedA2.url.path))
    #expect(FileManager.default.fileExists(atPath: stagedB1.url.path))
    #expect(FileManager.default.fileExists(atPath: stagedB2.url.path))

    // Simulate a cold restart with a fresh DurableAccountReceipts instance loading the persisted
    // additional-roots manifest; remove account A without calling cleanupTemporary first.
    let coldReceipts = DurableAccountReceipts(root: primaryRoot)
    try coldReceipts.removeAccount(ownerA.id)

    let digestA = try AccountDigest.of(ownerA.id)
    for root in [primaryRoot.url, extraRoot.url] {
      let bannerFilesDir = root.appendingPathComponent("ListBannerFiles", isDirectory: true)
        .appendingPathComponent(digestA, isDirectory: true)
      let bannerReceiptsDir = root.appendingPathComponent("ListBanners", isDirectory: true)
        .appendingPathComponent(digestA, isDirectory: true)
      #expect(!FileManager.default.fileExists(atPath: bannerFilesDir.path))
      #expect(!FileManager.default.fileExists(atPath: bannerReceiptsDir.path))
    }
    #expect(!FileManager.default.fileExists(atPath: stagedA1.url.path))
    #expect(!FileManager.default.fileExists(atPath: stagedA2.url.path))

    // Account B's receipts and multipart files across both roots must stay intact.
    #expect(FileManager.default.fileExists(atPath: stagedB1.url.path))
    #expect(FileManager.default.fileExists(atPath: stagedB2.url.path))
    #expect(try primaryJournal.receipt(listID: "list-3", owner: ownerB)?.temporaryFiles.count == 1)
    #expect(try extraJournal.receipt(listID: "list-4", owner: ownerB)?.temporaryFiles.count == 1)
  }

  @Test func listBannerStageTemporaryIsFencedAgainstConcurrentAccountRemoval() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)
    let ownerA = AccountRef(id: AccountID(userID: "banner-race-a"), sessionGeneration: 1)

    let armHook = Mutex(false)
    let barrier = AsyncBlockingBarrier()
    let fence = DurableAccountReceipts(root: root) { account in
      if account == ownerA.id, armHook.withLock({ $0 }) {
        barrier.enterAndBlockUntilReleased()
      }
    }
    fence.synchronize([ownerA], revision: 1)
    let journal = ListBannerJournal(root: root, fence: fence)
    try journal.synchronize([ownerA])
    let token = fence.registerRemover { account in
      try journal.removeAccount(account)
    }
    defer { fence.unregisterRemover(token) }

    let receipt = ListBannerReceipt(listID: "list-race", action: .set)
    try journal.claim(receipt, owner: ownerA)

    // Arm the barrier so the next stageTemporary write pauses inside fence.withWrite.
    armHook.withLock { $0 = true }
    let payload = Data("in-flight-multipart-bytes".utf8)
    let temp = ListBannerReceipt.Temporary(
      name: UUID(), sha256: SHA256.hash(data: payload).lowercaseHex)

    let writeOutcome: Task<Result<URL, any Error>, Never> = Task {
      await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          let result = Result {
            try journal.stageTemporary(payload, temporary: temp, receipt: receipt, owner: ownerA)
              .url
          }
          continuation.resume(returning: result)
        }
      }
    }

    await barrier.waitUntilEntered()
    let removalDone = Mutex(false)
    let removalTask = Task {
      try await fence.drainAndRemoveAccount(ownerA.id)
      removalDone.withLock { $0 = true }
    }

    // Wait until beginRemoval revokes admission on the fence before releasing the paused writer.
    while fence.isAdmitted(owner: ownerA) {
      await Task.yield()
    }
    #expect(!removalDone.withLock { $0 })
    barrier.release()

    let result = await writeOutcome.value
    try await removalTask.value

    switch result {
    case .success:
      Issue.record("In-flight stageTemporary must be rejected once removal revokes admission")
    case .failure(let error):
      #expect(error is OwnershipError)
    }

    let digestA = try AccountDigest.of(ownerA.id)
    let filesDir = root.url.appendingPathComponent("ListBannerFiles", isDirectory: true)
      .appendingPathComponent(digestA, isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: filesDir.path))

    // Late stageTemporary after removal must also fail without creating files.
    #expect(throws: OwnershipError.self) {
      _ = try journal.stageTemporary(payload, temporary: temp, receipt: receipt, owner: ownerA)
    }
    #expect(!FileManager.default.fileExists(atPath: filesDir.path))
  }

  @Test func listBannerRemovalRejectsSymlinkWithoutFollowingAndSucceedsOnRetry() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let supportDir = dir.appendingPathComponent("support", isDirectory: true)
    try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
    let root = try ApplicationSupportRoot.temporaryForTesting(supportDir)
    let ownerA = AccountRef(id: AccountID(userID: "banner-symlink"), sessionGeneration: 1)
    let journal = ListBannerJournal(root: root)
    try journal.synchronize([ownerA])

    let receipt = ListBannerReceipt(listID: "list-sym", action: .set)
    try journal.claim(receipt, owner: ownerA)
    let payload = Data("multipart-data".utf8)
    let temp = ListBannerReceipt.Temporary(
      name: UUID(), sha256: SHA256.hash(data: payload).lowercaseHex)
    let staged = try journal.stageTemporary(
      payload, temporary: temp, receipt: receipt, owner: ownerA)

    let externalSecret = dir.appendingPathComponent("external-secret")
    try Data("do-not-delete".utf8).write(to: externalSecret)
    try FileManager.default.removeItem(at: staged.url)
    try FileManager.default.createSymbolicLink(at: staged.url, withDestinationURL: externalSecret)

    #expect(throws: ListBannerError.corrupt) {
      try journal.removeAccount(ownerA.id)
    }
    #expect(try Data(contentsOf: externalSecret) == Data("do-not-delete".utf8))

    // Replace the symlink with a regular multipart file and verify retry cleans everything cleanly.
    try FileManager.default.removeItem(at: staged.url)
    try payload.write(to: staged.url)
    try journal.removeAccount(ownerA.id)
    let digestA = try AccountDigest.of(ownerA.id)
    let filesDir = root.url.appendingPathComponent("ListBannerFiles", isDirectory: true)
      .appendingPathComponent(digestA, isDirectory: true)
    let receiptsDir = root.url.appendingPathComponent("ListBanners", isDirectory: true)
      .appendingPathComponent(digestA, isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: filesDir.path))
    #expect(!FileManager.default.fileExists(atPath: receiptsDir.path))
    #expect(try Data(contentsOf: externalSecret) == Data("do-not-delete".utf8))
  }

  // MARK: - P01-53 & P01-59: Media removal drain, no-DB fence, blob cleanup & cleanup struct

  @Test func mediaRemovalDrainsInFlightStoreAndDeletesJustWrittenBlob() async throws {
    let dir = try makeTempDir()
    defer {
      RoostCacheDatabase.close(root: dir)
      try? FileManager.default.removeItem(at: dir)
    }
    let persistence = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "media-race"), sessionGeneration: 1)

    let seedCache = try MediaDiskCache(persistence: persistence, root: dir)
    let smallKey = MediaByteKey(
      scope: .account(owner.id), resource: "https://example.invalid/small", variant: "orig")
    _ = try await seedCache.store(Data("seed".utf8), for: smallKey, owner: owner)

    let barrier = AsyncBlockingBarrier()
    let events = Mutex<[String]>([])
    let slowCache = try MediaDiskCache(
      persistence: persistence, root: dir,
      writer: AtomicCacheFile { data, url in
        events.withLock { $0.append("stage-entered") }
        barrier.enterAndBlockUntilReleased()
        try AtomicCacheFile.writeStage(data, url, synchronize: nil)
        events.withLock { $0.append("stage-wrote") }
      })

    let bigPayload = Data(repeating: 0xAB, count: 256 * 1024)
    let bigKey = MediaByteKey(
      scope: .account(owner.id), resource: "https://example.invalid/big", variant: "orig")

    let storeTask = Task {
      do {
        _ = try await slowCache.store(bigPayload, for: bigKey, owner: owner)
        events.withLock { $0.append("store-succeeded") }
        return true
      } catch MediaCacheError.superseded {
        events.withLock { $0.append("store-superseded") }
        return false
      }
    }

    await barrier.waitUntilEntered()
    // Follow production removal order while the 256 KiB blob write is mid-flight.
    try RoostCacheDatabase.removeAccount(
      root: dir, account: owner.id, retiredGeneration: owner.sessionGeneration)
    let removeTask = Task {
      try await MediaDiskCache.removeAccountDirectoryOnDisk(root: dir, account: owner.id)
      events.withLock { $0.append("dir-removed") }
    }

    // Release the staged writer so it publishes the blob file after removal started; MediaIndexActor
    // must reject it, delete the just-written blob, and complete before removeAccountDirectoryOnDisk.
    barrier.release()

    let stored = try await storeTask.value
    try await removeTask.value
    #expect(!stored)
    let log = events.withLock { $0 }
    let supersededIndex = try #require(log.firstIndex(of: "store-superseded"))
    let removedIndex = try #require(log.firstIndex(of: "dir-removed"))
    #expect(supersededIndex < removedIndex)
    #expect(try seedCache.storedBytes() == 0)
    #expect(
      try RoostCacheDatabase.fetchInt(root: dir, sql: "SELECT COUNT(*) FROM media_entry") == 0)
    #expect(
      try RoostCacheDatabase.fetchInt(root: dir, sql: "SELECT COUNT(*) FROM media_blob") == 0)
  }

  @Test func mediaRemovalWithoutExistingDatabaseStillFencesLateWriterAndAllowsRelogin()
    async throws
  {
    let dir = try makeTempDir()
    defer {
      RoostCacheDatabase.close(root: dir)
      try? FileManager.default.removeItem(at: dir)
    }
    let persistence = try await PersistenceActor.open(inMemory: true)
    let account = AccountID(userID: "media-nodb")
    let oldOwner = AccountRef(id: account, sessionGeneration: 3)
    let reloginOwner = AccountRef(id: account, sessionGeneration: 1)
    let key = MediaByteKey(
      scope: .account(account), resource: "https://example.invalid/photo", variant: "orig")
    let bytes = Data(repeating: 0x42, count: 4096)

    // No roost-cache.sqlite exists yet when removeAccount runs.
    let dbURL = dir.appendingPathComponent(RoostCacheDatabase.fileName)
    #expect(!FileManager.default.fileExists(atPath: dbURL.path))
    try RoostCacheDatabase.removeAccount(
      root: dir, account: account, retiredGeneration: oldOwner.sessionGeneration)
    #expect(FileManager.default.fileExists(atPath: dbURL.path))
    #expect(
      try RoostCacheDatabase.fetchInt(root: dir, sql: "SELECT COUNT(*) FROM account_fence") == 1)

    let cache = try MediaDiskCache(persistence: persistence, root: dir)
    await #expect(throws: MediaCacheError.superseded) {
      _ = try await cache.store(bytes, for: key, owner: oldOwner)
    }
    #expect(try cache.storedBytes() == 0)

    // Simulate a cold restart where only SQLite account_fence remains: clear in-memory gate on
    // MediaIndexActor and close/reopen DB pool; late write must still fail via SQLite checkFence
    // and leave zero bytes on disk.
    RoostCacheDatabase.close(root: dir)
    MediaIndexActor.shared(root: dir).clearRemovalFence(account)
    await #expect(throws: MediaCacheError.superseded) {
      _ = try await cache.store(bytes, for: key, owner: oldOwner)
    }
    #expect(try cache.storedBytes() == 0)

    // Clearing the fence after removal completes allows a returning same-ID user at generation 1.
    try RoostCacheDatabase.clearAccountFence(root: dir, account: account)
    let saved = try await cache.store(bytes, for: key, owner: reloginOwner)
    #expect(saved.data == bytes)
    let loaded = try await cache.load(key, owner: reloginOwner)
    #expect(loaded?.data == bytes)

    // P01-59: cleanup completes without unused indexedBytes field/SUM query.
    let cleanup = try await cache.cleanup(force: true)
    #expect(cleanup == MediaCacheCleanup(removedEntries: 0, removedOrphans: 0, skipped: false))
  }

  @Test func mediaStoreCleansUpJustWrittenBlobWhenSQLiteFenceRejects() async throws {
    let dir = try makeTempDir()
    defer {
      RoostCacheDatabase.close(root: dir)
      try? FileManager.default.removeItem(at: dir)
    }
    let persistence = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "media-fence-cleanup"), sessionGeneration: 2)
    let accountKey = owner.id.storageKey
    let cache = try MediaDiskCache(
      persistence: persistence, root: dir,
      writer: AtomicCacheFile { data, url in
        try AtomicCacheFile.writeStage(data, url, synchronize: nil)
        // Simulate a fence appearing in SQLite mid-write while no in-memory retirement is set.
        try RoostCacheDatabase.executeSQL(
          root: dir,
          """
          INSERT INTO account_fence (account_key, retired_generation)
          VALUES ('\(accountKey)', \(owner.sessionGeneration));
          """)
      })

    let key = MediaByteKey(
      scope: .account(owner.id), resource: "https://example.invalid/fenced", variant: "orig")
    let payload = Data(repeating: 0xCD, count: 32 * 1024)

    await #expect(throws: MediaCacheError.superseded) {
      _ = try await cache.store(payload, for: key, owner: owner)
    }
    // Without calling removeAccountDirectoryOnDisk, storeMedia must have deleted the just-written
    // blob file and removed the empty account namespace directory.
    #expect(try cache.storedBytes() == 0)
    let nsDir = dir.appendingPathComponent("roost-media-v1", isDirectory: true)
      .appendingPathComponent(PersistenceActor.mediaNamespace(owner.id), isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: nsDir.path))
  }

  @Test func persistenceBeginRemovalDrainsInFlightMediaStore() async throws {
    let dir = try makeTempDir()
    defer {
      RoostCacheDatabase.close(root: dir)
      try? FileManager.default.removeItem(at: dir)
    }
    let persistence = try await PersistenceActor.open(inMemory: true)
    let accountMeta = metadata("media-begin-removal")
    try await install(accountMeta, into: persistence)
    let owner = accountMeta.credential.account

    let barrier = AsyncBlockingBarrier()
    let cache = try MediaDiskCache(
      persistence: persistence, root: dir,
      writer: AtomicCacheFile { data, url in
        barrier.enterAndBlockUntilReleased()
        try AtomicCacheFile.writeStage(data, url, synchronize: nil)
      })

    let key = MediaByteKey(
      scope: .account(owner.id), resource: "https://example.invalid/drain", variant: "orig")
    let payload = Data(repeating: 0x55, count: 64 * 1024)
    let revision = try #require(
      try await persistence.loadAccounts().accounts.first?.revision)

    let storeTask = Task {
      try await cache.store(payload, for: key, owner: owner)
    }

    await barrier.waitUntilEntered()
    let removalDone = Mutex(false)
    let removalTask = Task {
      defer { removalDone.withLock { $0 = true } }
      return try await persistence.beginRemoval(account: owner.id, expected: revision)
    }

    // Wait for the actual removal fence while the writer holds the media actor.
    let deadline = ContinuousClock.now + .seconds(5)
    while !cache.worker.isRetired(owner), !removalDone.withLock({ $0 }),
      ContinuousClock.now < deadline
    {
      await Task.yield()
    }
    #expect(cache.worker.isRetired(owner))
    #expect(!removalDone.withLock { $0 })
    barrier.release()
    await #expect(throws: MediaCacheError.superseded) {
      _ = try await storeTask.value
    }
    _ = try await removalTask.value
    #expect(removalDone.withLock { $0 })
    #expect(try cache.storedBytes() == 0)
  }

  // MARK: - P02-02: Fail-closed legacy SwiftData -> GRDB migration

  @Test func legacyMigrationFailsClosedOnCorruptRowsAndRecoversAfterRepair() throws {
    let dir = try makeTempDir()
    defer {
      RoostReadingDatabase.close(root: dir)
      try? FileManager.default.removeItem(at: dir)
    }
    let legacyStore = dir.appendingPathComponent("roost.store")
    let readingDB = dir.appendingPathComponent(RoostReadingDatabase.fileName)

    // 1. Empty legacy tables: returns cleanly without error and without creating corrupt state.
    try RoostReadingDatabase.executeRawSQL(
      at: legacyStore,
      """
      CREATE TABLE ZSEENSEQUENCERECORD (ZACCOUNTKEY TEXT, ZVALUE INTEGER, ZLASTCLEANUP REAL);
      CREATE TABLE ZSEENRECORD (
        ZKEY TEXT, ZACCOUNTKEY TEXT, ZPOSTKEY TEXT, ZOCCURRENCEDATA BLOB,
        ZLASTOBSERVEDAT REAL, ZOBSERVATIONORDER INTEGER, ZEXPOSURES INTEGER
      );
      CREATE TABLE ZSEENEVENTRECORD (
        ZEVENTID BLOB, ZACCOUNTKEY TEXT, ZOCCURRENCEKEY TEXT,
        ZOBSERVEDAT REAL, ZOBSERVATIONORDER INTEGER
      );
      CREATE TABLE ZREADINGHISTORYRECORD (
        ZACCOUNTKEY TEXT, ZPOSTKEY TEXT, ZIDENTITY BLOB, ZCONTENT BLOB,
        ZSEARCHTEXT TEXT, ZKINDS TEXT, ZSTATUS TEXT, ZOBSERVEDAT REAL, ZOBSERVATIONORDER INTEGER
      );
      CREATE TABLE ZREADINGHISTORYPOLICYRECORD (
        ZACCOUNTKEY TEXT, ZRETENTIONDAYS INTEGER, ZREVISION BLOB, ZCHANGEDAT REAL
      );
      """)
    try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: legacyStore)
    #expect(!FileManager.default.fileExists(atPath: readingDB.path))

    // Seed an existing row for another account B in destination roost-reading.sqlite to verify
    // target pre-existing rows never mask missing migrated rows or get disturbed on failure.
    let otherAccount = AccountID(userID: "existing-other")
    _ = try RoostReadingDatabase.shared(root: dir)
    RoostReadingDatabase.close(root: dir)
    let otherPostBytes = try JSONEncoder().encode(PostIdentity(postID: "other-1"))
    try RoostReadingDatabase.executeRawSQL(
      at: readingDB,
      """
      INSERT INTO reading_history
        (account_key, post_key, identity, content, search_text, search_normalized,
         search_norm_version, kinds, status, observed_at, observation_order)
      VALUES ('\(otherAccount.storageKey)', 'x:other-1', ?, NULL, '', '', 1, '|unknown|', 'missing', 1000, 1);
      """,
      blobArgs: [otherPostBytes])

    let accountA = AccountID(userID: "legacy-a")
    let post1Bytes = try JSONEncoder().encode(PostIdentity(postID: "p1"))
    let post2Bytes = try JSONEncoder().encode(PostIdentity(postID: "p2"))
    let validUUID = uuidBytes(UUID())

    // 2. All-bad rows: must throw corruptLegacyMigration (NOT silently return early!).
    try RoostReadingDatabase.executeRawSQL(
      at: legacyStore,
      """
      INSERT INTO ZREADINGHISTORYRECORD
        (ZACCOUNTKEY, ZPOSTKEY, ZIDENTITY, ZCONTENT, ZSEARCHTEXT, ZKINDS, ZSTATUS, ZOBSERVEDAT, ZOBSERVATIONORDER)
      VALUES ('\(accountA.storageKey)', 'x:p2', NULL, NULL, '', '|text|', 'missing', 10.0, 2);
      """)
    #expect(throws: ReadingDatabaseError.corruptLegacyMigration) {
      try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: legacyStore)
    }
    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT int_value FROM reading_meta WHERE key = 'migrated_from_swiftdata'") == nil)

    // 3. Mixed valid + bad rows (valid p1 + corrupt NULL ZIDENTITY p2 + valid policy).
    try RoostReadingDatabase.executeRawSQL(
      at: legacyStore,
      """
      INSERT INTO ZREADINGHISTORYRECORD
        (ZACCOUNTKEY, ZPOSTKEY, ZIDENTITY, ZCONTENT, ZSEARCHTEXT, ZKINDS, ZSTATUS, ZOBSERVEDAT, ZOBSERVATIONORDER)
      VALUES ('\(accountA.storageKey)', 'x:p1', ?, NULL, 'hello', '|text|', 'missing', 9.0, 1);
      """,
      blobArgs: [post1Bytes])
    try RoostReadingDatabase.executeRawSQL(
      at: legacyStore,
      """
      INSERT INTO ZREADINGHISTORYPOLICYRECORD (ZACCOUNTKEY, ZRETENTIONDAYS, ZREVISION, ZCHANGEDAT)
      VALUES ('\(accountA.storageKey)', 30, ?, 5.0);
      """,
      blobArgs: [validUUID])
    try RoostReadingDatabase.executeRawSQL(
      at: legacyStore,
      """
      INSERT INTO ZSEENEVENTRECORD (ZEVENTID, ZACCOUNTKEY, ZOCCURRENCEKEY, ZOBSERVEDAT, ZOBSERVATIONORDER)
      VALUES (?, '\(accountA.storageKey)', 'occ-1', 9.0, 1);
      """,
      blobArgs: [Data([1, 2, 3])])  // Corrupt 3-byte UUID.

    #expect(throws: ReadingDatabaseError.corruptLegacyMigration) {
      try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: legacyStore)
    }

    // Source tables remain intact; destination has neither migrated rows nor migrated flag.
    #expect(
      try RoostReadingDatabase.queryInt(
        at: legacyStore, "SELECT COUNT(*) FROM ZREADINGHISTORYRECORD")
        == 2)
    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT COUNT(*) FROM reading_history WHERE account_key = '\(accountA.storageKey)'") == 0)
    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT COUNT(*) FROM reading_history WHERE account_key = '\(otherAccount.storageKey)'")
        == 1)
    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT int_value FROM reading_meta WHERE key = 'migrated_from_swiftdata'") == nil)

    // 4. Repair both corrupt rows in legacy source and re-run migration -> succeeds with all rows.
    try RoostReadingDatabase.executeRawSQL(
      at: legacyStore,
      "UPDATE ZREADINGHISTORYRECORD SET ZIDENTITY = ? WHERE ZPOSTKEY = 'x:p2';",
      blobArgs: [post2Bytes])
    try RoostReadingDatabase.executeRawSQL(
      at: legacyStore,
      "UPDATE ZSEENEVENTRECORD SET ZEVENTID = ? WHERE ZOCCURRENCEKEY = 'occ-1';",
      blobArgs: [uuidBytes(UUID())])

    try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: legacyStore)
    RoostReadingDatabase.close(root: dir)

    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT int_value FROM reading_meta WHERE key = 'migrated_from_swiftdata'") == 1)
    let migratedPosts = try RoostReadingDatabase.queryStrings(
      at: readingDB,
      """
      SELECT post_key FROM reading_history
      WHERE account_key = '\(accountA.storageKey)'
      ORDER BY post_key ASC
      """)
    #expect(migratedPosts == ["x:p1", "x:p2"])
    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT COUNT(*) FROM reading_history WHERE account_key = '\(otherAccount.storageKey)'")
        == 1)
    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT COUNT(*) FROM seen_event WHERE account_key = '\(accountA.storageKey)'") == 1)
    #expect(
      try RoostReadingDatabase.queryInt(
        at: readingDB,
        "SELECT retention_days FROM reading_history_policy WHERE account_key = '\(accountA.storageKey)'"
      ) == 30)
  }

  // MARK: - P02-32: SensitiveSettingsJournal reconciliation after re-login

  @Test func sensitiveSettingsReconciliationAcrossReloginSwitchReplacementCrossAccountAndRemoval()
    async throws
  {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)
    let accountA = AccountID(userID: "sensitive-a")
    let accountB = AccountID(userID: "sensitive-b")
    let ownerA1 = AccountRef(id: accountA, sessionGeneration: 1)
    let ownerA2 = AccountRef(id: accountA, sessionGeneration: 2)
    let ownerA3 = AccountRef(id: accountA, sessionGeneration: 3)
    let ownerA4 = AccountRef(id: accountA, sessionGeneration: 4)
    let ownerB1 = AccountRef(id: accountB, sessionGeneration: 1)

    let fence = DurableAccountReceipts(root: root)
    fence.synchronize([ownerA1, ownerB1], revision: 1)
    let journal = SensitiveSettingsJournal(root: root, fence: fence)

    var attempt1 = SensitiveSettingsAttempt(owner: ownerA1, desired: true)
    try await journal.begin(attempt1)
    attempt1.phase = .unknown
    attempt1.dispatched = true
    try await journal.update(attempt1)
    #expect(await journal.canReconcile(attempt1))

    // Normal multi-account switch: account B cannot finish account A's receipt.
    await #expect(throws: OwnershipError.self) {
      try await journal.finish(attempt1, authorizedBy: ownerB1)
    }
    #expect(try await journal.pending(owner: accountA) == attempt1)

    // Re-login same account A bumps sessionGeneration to 2.
    fence.synchronize([ownerA2, ownerB1], revision: 2)

    // Stale generation 1 cannot finish (1-arg or 2-arg) or start new attempts.
    await #expect(throws: OwnershipError.self) {
      try await journal.finish(attempt1)
    }
    await #expect(throws: OwnershipError.self) {
      try await journal.finish(attempt1, authorizedBy: ownerA1)
    }
    await #expect(throws: OwnershipError.self) {
      try await journal.finish(attempt1, authorizedBy: ownerB1)
    }

    // Mismatched / replaced attempt identity is rejected without clearing the receipt.
    var mismatched = attempt1
    mismatched.dispatched = false
    await #expect(throws: SensitiveSettingsJournalError.self) {
      try await journal.finish(mismatched, authorizedBy: ownerA2)
    }
    let differentAttempt = SensitiveSettingsAttempt(owner: ownerA1, desired: true)
    await #expect(throws: SensitiveSettingsJournalError.self) {
      try await journal.finish(differentAttempt, authorizedBy: ownerA2)
    }
    #expect(try await journal.pending(owner: accountA) == attempt1)

    // Verified current same-account session (gen 2) reconciles exact attempt1 and unlocks new writes.
    try await journal.finish(attempt1, authorizedBy: ownerA2)
    #expect(try await journal.pending(owner: accountA) == nil)

    // Active in-flight attempt from gen 2 cannot be finished by gen 3 until it ends (superseded
    // update(.unknown) releases the in-memory active lock so gen 3 can then reconcile it).
    let attempt2 = SensitiveSettingsAttempt(owner: ownerA2, desired: false)
    try await journal.begin(attempt2)
    fence.synchronize([ownerA3, ownerB1], revision: 3)
    #expect(!(await journal.canReconcile(attempt2)))
    await #expect(throws: SensitiveSettingsJournalError.self) {
      try await journal.finish(attempt2, authorizedBy: ownerA3)
    }
    var unknown2 = attempt2
    unknown2.phase = .unknown
    unknown2.dispatched = true
    await #expect(throws: OwnershipError.self) {
      try await journal.update(unknown2)
    }
    // After the superseded update(.unknown) failed, active is released and gen 3 reconciles the
    // on-disk pending receipt (still matching original attempt2).
    #expect(await journal.canReconcile(attempt2))
    try await journal.finish(attempt2, authorizedBy: ownerA3)
    #expect(try await journal.pending(owner: accountA) == nil)

    // Removal barrier blocks reconciliation by any generation.
    var attempt3 = SensitiveSettingsAttempt(owner: ownerA3, desired: true)
    try await journal.begin(attempt3)
    attempt3.phase = .unknown
    attempt3.dispatched = true
    try await journal.update(attempt3)
    fence.beginRemoval(accountA)
    await #expect(throws: OwnershipError.self) {
      try await journal.finish(attempt3, authorizedBy: ownerA3)
    }
    await #expect(throws: OwnershipError.self) {
      try await journal.finish(attempt3, authorizedBy: ownerA4)
    }
    #expect(try await journal.pending(owner: accountA) == attempt3)
  }

  // MARK: - P01-78: retainReadingHistory fails closed on activeAccountSnapshot failure

  @Test func retainReadingHistoryAbortsWhenActiveAccountSnapshotFailsAndStillSweepsOrphans()
    async throws
  {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let metaA = metadata("hist-keep-a")
    let metaB = metadata("hist-keep-b")
    try await install(metaA, into: persistence)
    try await install(metaB, into: persistence)

    let ownerA = metaA.credential.account
    let ownerB = metaB.credential.account
    let ownerOrphan = AccountRef(id: AccountID(userID: "hist-orphan"), sessionGeneration: 1)

    let seen = try SeenStore(persistence: persistence)
    let history = seen.readingHistory
    let now = Date(timeIntervalSince1970: 10_000)

    func recordOne(postID: String, owner: AccountRef) async throws {
      let query = QueryIdentity(account: owner.id, timeline: .home)
      let post = PostIdentity(postID: postID)
      let occ = OccurrenceIdentity(
        entry: EntryIdentity(query: query, entryID: "e-\(postID)"), post: post, sortIndex: "1")
      let obs = SeenObservation(owner: owner, occurrence: occ, observedAt: now)
      let content = ReadingHistoryContent(
        text: "text-\(postID)", authorName: "Author", authorHandle: "author", kinds: [.text])
      _ = try await seen.observe([
        SeenHistoryObservation(event: obs, content: content, startedAt: now)
      ])
    }

    try await recordOne(postID: "a-1", owner: ownerA)
    try await recordOne(postID: "b-1", owner: ownerB)
    try await recordOne(postID: "o-1", owner: ownerOrphan)

    // Inject activeAccountSnapshot failure and call retainAccounts with a stale list missing B:
    // must propagate the error and delete NOTHING.
    await persistence.setBeforeActiveAccountSnapshotForTesting {
      throw RegressionTestError.injectedSnapshotFailure
    }
    await #expect(throws: RegressionTestError.injectedSnapshotFailure) {
      try await history.retainAccounts([ownerA.id])
    }
    await persistence.setBeforeActiveAccountSnapshotForTesting(nil)

    #expect(try await history.read(owner: ownerA, now: now).entries.map(\.id.postID) == ["a-1"])
    #expect(try await history.read(owner: ownerB, now: now).entries.map(\.id.postID) == ["b-1"])
    #expect(
      try await history.read(owner: ownerOrphan, now: now).entries.map(\.id.postID) == ["o-1"])

    // When activeAccountSnapshot succeeds, stale list [A] still preserves active B while sweeping
    // orphan O.
    try await history.retainAccounts([ownerA.id])
    #expect(try await history.read(owner: ownerA, now: now).entries.map(\.id.postID) == ["a-1"])
    #expect(try await history.read(owner: ownerB, now: now).entries.map(\.id.postID) == ["b-1"])
    await #expect(throws: ReadingHistoryError.self) {
      _ = try await history.read(owner: ownerOrphan, now: now)
    }
  }

  @Test @MainActor func retainReadingHistoryFailsClosedOnCorruptAccountRow() async throws {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let context = ModelContext(container)
    let validMeta = metadata("hist-valid-corrupt-test")
    context.insert(AccountRecord(AccountRowData(validMeta)))
    let broken = AccountRecord(AccountRowData(metadata("hist-corrupt-row")))
    broken.generation = "not-a-number"
    context.insert(broken)
    try context.save()

    let persistence = PersistenceActor(modelContainer: container)
    let seen = try SeenStore(persistence: persistence)
    let history = seen.readingHistory
    let owner = validMeta.credential.account
    let now = Date(timeIntervalSince1970: 15_000)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let post = PostIdentity(postID: "keep-me")
    let obs = SeenObservation(
      owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(query: query, entryID: "e-keep"), post: post, sortIndex: "1"),
      observedAt: now)
    _ = try await seen.observe([
      SeenHistoryObservation(
        event: obs,
        content: ReadingHistoryContent(
          text: "Keep me", authorName: "Author", authorHandle: "author", kinds: [.text]),
        startedAt: now)
    ])

    await #expect(throws: PersistenceError.corruptRecord) {
      try await history.retainAccounts([])
    }
    #expect(try await history.read(owner: owner, now: now).entries.map(\.id) == [post])
  }

  // MARK: - T03-05 & P02-19: Single-item delete preserves cursor + isolates old exposures

  @Test func singleItemDeletePreservesPaginationCursorAndIsolatesOldExposures() async throws {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: persistence)
    let history = seen.readingHistory
    let owner = AccountRef(id: AccountID(userID: "history-pager"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let t0 = Date(timeIntervalSince1970: 20_000)

    // Record 101 distinct posts (orders 1...101).
    var batch: [SeenHistoryObservation] = []
    for index in 1...101 {
      let post = PostIdentity(postID: "post-\(index)")
      let occ = OccurrenceIdentity(
        entry: EntryIdentity(query: query, entryID: "entry-\(index)"), post: post,
        sortIndex: String(index))
      let obs = SeenObservation(owner: owner, occurrence: occ, observedAt: t0)
      let content = ReadingHistoryContent(
        text: "Body for post \(index)", authorName: "Author", authorHandle: "handle",
        kinds: [.text])
      batch.append(SeenHistoryObservation(event: obs, content: content, startedAt: t0))
    }
    _ = try await seen.observe(batch)

    // Re-observe post-101 to exercise the narrowed 3-column SELECT update path (P02-19).
    let reObsTime = t0.addingTimeInterval(1)
    let rePost = PostIdentity(postID: "post-101")
    let reOcc = OccurrenceIdentity(
      entry: EntryIdentity(query: query, entryID: "entry-101-again"), post: rePost,
      sortIndex: "101-again")
    let reObs = SeenObservation(owner: owner, occurrence: reOcc, observedAt: reObsTime)
    let reContent = ReadingHistoryContent(
      text: "Updated body for post 101", authorName: "Author", authorHandle: "handle",
      kinds: [.text])
    _ = try await seen.observe([
      SeenHistoryObservation(event: reObs, content: reContent, startedAt: reObsTime)
    ])

    // Capture a start time BEFORE deletions to verify old-exposure isolation.
    let staleStartedAt = reObsTime.addingTimeInterval(1)

    // Load page 1 (50 items: 101 down to 52).
    let readNow = reObsTime.addingTimeInterval(10)
    let page1 = try await history.read(owner: owner, cursor: nil, limit: 50, now: readNow)
    #expect(page1.entries.count == 50)
    #expect(page1.entries.first?.id == PostIdentity(postID: "post-101"))
    #expect(page1.entries.last?.id == PostIdentity(postID: "post-52"))
    let cursor1 = try #require(page1.next)

    // Delete first row (101), page boundary row (52), first row of next page (51), and middle
    // row of next page (30).
    let deleteAt = reObsTime.addingTimeInterval(5)
    for id in ["post-101", "post-52", "post-51", "post-30"] {
      try await history.delete(PostIdentity(postID: id), owner: owner, now: deleteAt)
    }

    // Old exposure started before deleteAt must NOT resurrect deleted post-101.
    let lateOldObs = SeenObservation(
      owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(query: query, entryID: "late-old-101"), post: rePost,
        sortIndex: "late-101"),
      observedAt: deleteAt)
    _ = try await seen.observe([
      SeenHistoryObservation(event: lateOldObs, content: reContent, startedAt: staleStartedAt)
    ])
    let checkResurrect = try await history.entries([rePost], owner: owner, now: readNow)
    #expect(checkResurrect.isEmpty)

    // New post observed AFTER deleteAt sits above page1's observation ceiling and must not shift
    // or duplicate subsequent pages.
    let afterDeleteAt = deleteAt.addingTimeInterval(2)
    let newPost = PostIdentity(postID: "post-102")
    let newObs = SeenObservation(
      owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(query: query, entryID: "entry-102"), post: newPost, sortIndex: "102"),
      observedAt: afterDeleteAt)
    _ = try await seen.observe([
      SeenHistoryObservation(
        event: newObs,
        content: ReadingHistoryContent(
          text: "Newest", authorName: "Author", authorHandle: "handle", kinds: [.text]),
        startedAt: afterDeleteAt)
    ])

    // Continue paginating from cursor1 without reloading: zero errors, zero skips, zero duplicates.
    var remaining: [String] = []
    var nextCursor: ReadingHistoryCursor? = cursor1
    while let cursor = nextCursor {
      let page = try await history.read(owner: owner, cursor: cursor, limit: 50, now: readNow)
      remaining.append(contentsOf: page.entries.map(\.id.postID))
      nextCursor = page.next
    }
    let expectedRemaining = (1...51).reversed()
      .filter { $0 != 51 && $0 != 30 }
      .map { "post-\($0)" }
    #expect(remaining == expectedRemaining)
    #expect(!remaining.contains("post-102"))

    // Clear-all (delete(nil)) MUST still mint a new revision and invalidate old cursors.
    try await history.delete(nil, owner: owner, now: afterDeleteAt.addingTimeInterval(1))
    await #expect(throws: ReadingHistoryError.self) {
      _ = try await history.read(owner: owner, cursor: cursor1, limit: 50, now: readNow)
    }
  }

  // MARK: - P02-58: ThreadDraftStore validateThreadItem returns decoded ThreadDraft

  @Test func threadDraftBeginPublicationValidatesAndUsesDecodedThread() async throws {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let threads = ThreadDraftStore(persistence: persistence)
    let owner = AccountRef(id: AccountID(userID: "thread-perf"), sessionGeneration: 1)
    let context = UUID()
    try await persistence.beginLogin(account: owner.id, contextID: context)
    try await persistence.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await persistence.commitLogin(contextID: context)
    try await persistence.finishLoginCleanup(contextID: context)

    let item1 = Draft(owner: owner.id, target: .newPost, text: "First thread item")
    let item2 = Draft(owner: owner.id, target: .newPost, text: "Second thread item")
    let saved = try await threads.save(
      ThreadDraft(owner: owner.id, items: [item1, item2]), owner: owner)

    let grant = try await threads.begin(saved, owner: owner)
    let prepared1 = try #require(try await threads.prepareNext(grant, owner: owner))
    let receipt1 = try await threads.beginPublication(prepared1, grant: grant, owner: owner)
    #expect(receipt1.draftID == prepared1.id)

    let post1 = PostIdentity(postID: "published-1")
    try await persistence.confirmDraftPublication(receipt1, post: post1, owner: owner)
    let confirmation1 = ThreadPostConfirmation(
      itemID: prepared1.id, post: post1,
      author: UserIdentity(userID: owner.id.userID), parent: nil, conversation: post1)
    _ = try await threads.confirm(confirmation1, grant: grant, owner: owner)

    // Before prepareNext advances item2's target to .reply(post1), stale item2 with .newPost must
    // be rejected by the confirmed.last reply-target check.
    let staleItem2 = saved.items[1]
    await #expect(throws: DraftError.changed) {
      _ = try await threads.beginPublication(staleItem2, grant: grant, owner: owner)
    }

    let prepared2 = try #require(try await threads.prepareNext(grant, owner: owner))
    #expect(prepared2.target == .reply(post1))
    let receipt2 = try await threads.beginPublication(prepared2, grant: grant, owner: owner)
    #expect(receipt2.draftID == prepared2.id)
    await threads.end(grant)
  }
}
