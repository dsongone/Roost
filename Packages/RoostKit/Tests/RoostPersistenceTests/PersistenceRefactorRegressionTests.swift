import Dispatch
import Foundation
import RoostDomain
import RoostIdentity
import Synchronization
import Testing

@testable import RoostPersistence

private final class RefactorTestBarrier: Sendable {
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

private enum RefactorTestReceiptError: Error, Sendable, Equatable {
  case tooLarge
  case corrupt
}

private struct RefactorTestReceipt: Codable, Sendable, Equatable {
  let label: String
}

@Suite("Persistence Refactor Regression Tests")
struct PersistenceRefactorRegressionTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-persist-refactor-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func install(
    _ id: String, store: PersistenceActor, generation: UInt64 = 1
  ) async throws -> AccountRef {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: generation)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }

  // MARK: - P01-11: Explicit AccountRef receipt write, fence revocation & drainWrites

  @Test func receiptWriteWithExplicitAccountRefSucceedsActiveAndRejectsRevokedOrStale() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)

    let accountA = AccountID(userID: "p01-11-a")
    let accountB = AccountID(userID: "p01-11-b")
    let ownerA1 = AccountRef(id: accountA, sessionGeneration: 1)
    let ownerA2 = AccountRef(id: accountA, sessionGeneration: 2)
    let ownerB1 = AccountRef(id: accountB, sessionGeneration: 1)

    let fence = DurableAccountReceipts(root: root)
    fence.synchronize([ownerA1, ownerB1], revision: 1)

    var storage = AccountReceiptStorage(
      root: root, name: "ExplicitRefTest", folders: false, fence: fence)
    try storage.synchronize([ownerA1, ownerB1])

    let urlA = try storage.file(ownerA1)
    let urlB = try storage.file(ownerB1)

    // Active account write succeeds and reads back cleanly.
    try storage.write(
      RefactorTestReceipt(label: "active-a"), to: urlA, owner: ownerA1, maximumBytes: 1024,
      tooLarge: RefactorTestReceiptError.tooLarge)
    let readA: RefactorTestReceipt? = try storage.read(
      urlA, maximumBytes: 1024, corrupt: RefactorTestReceiptError.corrupt)
    #expect(readA == RefactorTestReceipt(label: "active-a"))

    // Oversized write fails before writing bytes.
    #expect(throws: RefactorTestReceiptError.tooLarge) {
      try storage.write(
        RefactorTestReceipt(label: String(repeating: "x", count: 256)), to: urlA, owner: ownerA1,
        maximumBytes: 32, tooLarge: RefactorTestReceiptError.tooLarge)
    }

    // Revoking account A on the fence rejects subsequent writes using explicit ownerA1 even when
    // using a previously computed URL, while account B remains admitted.
    fence.beginRemoval(accountA)
    #expect(!fence.isAdmitted(owner: ownerA1))
    #expect(throws: OwnershipError.self) {
      try storage.write(
        RefactorTestReceipt(label: "after-removal"), to: urlA, owner: ownerA1, maximumBytes: 1024,
        tooLarge: RefactorTestReceiptError.tooLarge)
    }

    try storage.write(
      RefactorTestReceipt(label: "active-b"), to: urlB, owner: ownerB1, maximumBytes: 1024,
      tooLarge: RefactorTestReceiptError.tooLarge)
    let readB: RefactorTestReceipt? = try storage.read(
      urlB, maximumBytes: 1024, corrupt: RefactorTestReceiptError.corrupt)
    #expect(readB == RefactorTestReceipt(label: "active-b"))

    // Re-login at generation 2 re-admits account A while keeping retired generation 1 rejected.
    fence.synchronize([ownerA2, ownerB1], revision: 2)
    try storage.synchronize([ownerA2, ownerB1])
    #expect(!fence.isAdmitted(owner: ownerA1))
    #expect(fence.isAdmitted(owner: ownerA2))
    #expect(throws: OwnershipError.self) {
      try storage.write(
        RefactorTestReceipt(label: "stale-gen-1"), to: urlA, owner: ownerA1, maximumBytes: 1024,
        tooLarge: RefactorTestReceiptError.tooLarge)
    }
    try storage.write(
      RefactorTestReceipt(label: "relogin-gen-2"), to: urlA, owner: ownerA2, maximumBytes: 1024,
      tooLarge: RefactorTestReceiptError.tooLarge)
    let readA2: RefactorTestReceipt? = try storage.read(
      urlA, maximumBytes: 1024, corrupt: RefactorTestReceiptError.corrupt)
    #expect(readA2 == RefactorTestReceipt(label: "relogin-gen-2"))
  }

  @Test func receiptWriteDrainsInFlightWriterAndRechecksRevocationBeforeFinishingRemoval()
    async throws
  {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)
    let ownerA = AccountRef(id: AccountID(userID: "p01-11-drain"), sessionGeneration: 1)

    let barrier = RefactorTestBarrier()
    let armHook = Mutex(false)
    let events = Mutex<[String]>([])

    let fence = DurableAccountReceipts(root: root) { account in
      if account == ownerA.id, armHook.withLock({ $0 }) {
        events.withLock { $0.append("writer-entered-fence") }
        barrier.enterAndBlockUntilReleased()
      }
    }
    fence.synchronize([ownerA], revision: 1)

    let journal = ListBannerJournal(root: root, fence: fence)
    try journal.synchronize([ownerA])
    let removerToken = fence.registerRemover { account in
      events.withLock { $0.append("remover-running") }
      try journal.removeAccount(account)
    }
    defer { fence.unregisterRemover(removerToken) }

    let receipt = ListBannerReceipt(listID: "list-drain-1", action: .set)
    armHook.withLock { $0 = true }

    // Block an explicit-AccountRef AccountReceiptStorage.write inside fence.withWrite(owner:).
    let writeOutcome: Task<Result<Void, any Error>, Never> = Task {
      await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          let result = Result {
            try journal.claim(receipt, owner: ownerA)
          }
          events.withLock { $0.append("writer-exited") }
          continuation.resume(returning: result)
        }
      }
    }

    await barrier.waitUntilEntered()

    let removalCompleted = Mutex(false)
    let removalTask = Task {
      try await fence.drainAndRemoveAccount(ownerA.id)
      events.withLock { $0.append("removal-completed") }
      removalCompleted.withLock { $0 = true }
    }

    // Wait until beginRemoval revokes admission; drainWrites must still be waiting on the writer.
    while fence.isAdmitted(owner: ownerA) {
      await Task.yield()
    }
    #expect(!removalCompleted.withLock { $0 })
    #expect(!events.withLock { $0 }.contains("remover-running"))

    barrier.release()

    let writeResult = await writeOutcome.value
    try await removalTask.value

    switch writeResult {
    case .success:
      Issue.record("Paused write must be rejected by post-hook fence re-check once removal begins")
    case .failure(let error):
      #expect(error is OwnershipError)
    }

    let log = events.withLock { $0 }
    let removerIndex = try #require(log.firstIndex(of: "remover-running"))
    let completedIndex = try #require(log.firstIndex(of: "removal-completed"))
    #expect(removerIndex < completedIndex)

    // Verify no receipt file leaked onto disk after removal drained.
    let digestA = try AccountDigest.of(ownerA.id)
    let bannersDir = root.url.appendingPathComponent("ListBanners", isDirectory: true)
      .appendingPathComponent(digestA, isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: bannersDir.path))
  }

  // MARK: - P01-100: Shared AccountSessionFence across DurableAccountReceipts and AttachmentStore

  @Test func sharedSessionFenceEnforcesGenerationsRemovalAndReloginAcrossBothStores() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let receiptRoot = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("receipts", isDirectory: true))
    let attachmentRoot = dir.appendingPathComponent("attachments", isDirectory: true)
    try FileManager.default.createDirectory(at: receiptRoot.url, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: attachmentRoot, withIntermediateDirectories: true)

    let sourceFile = dir.appendingPathComponent("sample.txt")
    try Data("attachment-payload".utf8).write(to: sourceFile)

    let accountA = AccountID(userID: "p01-100-a")
    let accountB = AccountID(userID: "p01-100-b")
    let ownerA1 = AccountRef(id: accountA, sessionGeneration: 1)
    let ownerA2 = AccountRef(id: accountA, sessionGeneration: 2)
    let ownerA3 = AccountRef(id: accountA, sessionGeneration: 3)
    let ownerB1 = AccountRef(id: accountB, sessionGeneration: 1)

    let receipts = DurableAccountReceipts(root: receiptRoot)
    let attachments = AttachmentStore(root: attachmentRoot, gated: true)

    // Before first synchronize, gated AttachmentStore rejects writes while unsynchronized
    // DurableAccountReceipts preserves its distinct pre-sync admission policy.
    #expect(throws: OwnershipError.self) {
      _ = try attachments.importFile(from: sourceFile, owner: ownerA1, contentType: "text/plain")
    }
    #expect(receipts.isAdmitted(owner: ownerA1))

    // Synchronize revision 2 with [A1, B1].
    receipts.synchronize([ownerA1, ownerB1], revision: 2)
    attachments.synchronize([ownerA1, ownerB1], revision: 2)

    #expect(receipts.isAdmitted(owner: ownerA1))
    #expect(receipts.isAdmitted(owner: ownerB1))
    #expect(!receipts.isAdmitted(owner: ownerA2))
    _ = try attachments.importFile(from: sourceFile, owner: ownerA1, contentType: "text/plain")
    #expect(throws: OwnershipError.self) {
      _ = try attachments.importFile(from: sourceFile, owner: ownerA2, contentType: "text/plain")
    }

    // Stale revision 1 must be ignored by both stores (B1 remains admitted).
    receipts.synchronize([ownerA1], revision: 1)
    attachments.synchronize([ownerA1], revision: 1)
    #expect(receipts.isAdmitted(owner: ownerB1))
    _ = try attachments.importFile(from: sourceFile, owner: ownerB1, contentType: "text/plain")

    // Newer generation A2 at revision 3 supersedes A1 in both stores.
    receipts.synchronize([ownerA2, ownerB1], revision: 3)
    attachments.synchronize([ownerA2, ownerB1], revision: 3)
    #expect(!receipts.isAdmitted(owner: ownerA1))
    #expect(receipts.isAdmitted(owner: ownerA2))
    #expect(throws: OwnershipError.self) {
      _ = try attachments.importFile(from: sourceFile, owner: ownerA1, contentType: "text/plain")
    }
    _ = try attachments.importFile(from: sourceFile, owner: ownerA2, contentType: "text/plain")

    // beginRemoval fences current generation A2 and prevents re-admitting retired generation <= 2.
    receipts.beginRemoval(accountA)
    attachments.beginRemoval(accountA)
    #expect(!receipts.isAdmitted(owner: ownerA2))
    #expect(throws: OwnershipError.self) {
      _ = try attachments.importFile(from: sourceFile, owner: ownerA2, contentType: "text/plain")
    }

    receipts.synchronize([ownerA2, ownerB1], revision: 4)
    attachments.synchronize([ownerA2, ownerB1], revision: 4)
    #expect(!receipts.isAdmitted(owner: ownerA2))
    #expect(throws: OwnershipError.self) {
      _ = try attachments.importFile(from: sourceFile, owner: ownerA2, contentType: "text/plain")
    }

    // Re-login with strictly newer generation A3 at revision 5 succeeds in both stores.
    receipts.synchronize([ownerA3, ownerB1], revision: 5)
    attachments.synchronize([ownerA3, ownerB1], revision: 5)
    #expect(receipts.isAdmitted(owner: ownerA3))
    #expect(!receipts.isAdmitted(owner: ownerA2))
    _ = try attachments.importFile(from: sourceFile, owner: ownerA3, contentType: "text/plain")
    #expect(throws: OwnershipError.self) {
      _ = try attachments.importFile(from: sourceFile, owner: ownerA2, contentType: "text/plain")
    }

    // Ungated AttachmentStore preserves its separate admission policy: accepts AccountID imports
    // until beginRemoval fences the account.
    let ungatedAttachments = AttachmentStore(
      root: dir.appendingPathComponent("ungated", isDirectory: true), gated: false)
    _ = try ungatedAttachments.importFile(
      from: sourceFile, owner: accountA, contentType: "text/plain")
    ungatedAttachments.beginRemoval(accountA)
    #expect(throws: OwnershipError.self) {
      _ = try ungatedAttachments.importFile(
        from: sourceFile, owner: accountA, contentType: "text/plain")
    }
  }

  // MARK: - P01-34: Merged draft publication release transaction invariants

  @Test func abandonPublicationClearsUnconfirmedPlainAndVerificationPendingReceipts() async throws {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("p01-34-unconfirmed", store: persistence)
    let drafts = DraftStore(persistence: persistence)

    // 1. Plain draft (verificationPending == false, post == nil).
    let plainSaved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "plain draft"), owner: owner)
    let plainReceipt = try await drafts.beginPublication(plainSaved, owner: owner)
    #expect(plainReceipt.post == nil)
    #expect(!plainReceipt.verificationPending)

    // Wrong attempt UUID must fail with DraftError.changed and keep receipt intact.
    await #expect(throws: DraftError.changed) {
      _ = try await drafts.abandonPublication(plainSaved.id, attempt: UUID(), owner: owner)
    }
    #expect(try await drafts.publication(for: plainSaved.id, owner: owner) == plainReceipt)

    let plainReleased = try await drafts.abandonPublication(
      plainSaved.id, attempt: plainReceipt.attempt, owner: owner)
    #expect(plainReleased.revision != plainSaved.revision)
    #expect(try await drafts.publication(for: plainSaved.id, owner: owner) == nil)

    // 2. Verification-pending draft (verificationPending == true, post == nil) can still be
    // abandoned before confirmation because no remote post exists.
    let communityTarget = DraftTarget.community(
      CommunityDraftTarget(id: "comm-42", name: "Swift Birds", broadcast: true))
    let pendingSaved = try await drafts.save(
      Draft(owner: owner.id, target: communityTarget, text: "community draft"), owner: owner)
    let pendingReceipt = try await drafts.beginPublication(
      pendingSaved, owner: owner, requiresCommunityVerification: true)
    #expect(pendingReceipt.post == nil)
    #expect(pendingReceipt.verificationPending)

    let pendingReleased = try await drafts.abandonPublication(
      pendingSaved.id, attempt: pendingReceipt.attempt, owner: owner)
    #expect(pendingReleased.revision != pendingSaved.revision)
    #expect(try await drafts.publication(for: pendingSaved.id, owner: owner) == nil)
  }

  @Test func abandonAndAcknowledgeRejectConfirmedPostAndPreserveVerificationPendingInvariant()
    async throws
  {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("p01-34-confirmed", store: persistence)
    let drafts = DraftStore(persistence: persistence)

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let photo = DraftAttachment(
      relativePath: "photo.jpg", contentType: "image/jpeg", byteCount: 16,
      upload: UploadedMedia(mediaID: "media-1", byteCount: 16, sha256: "aa11", uploadedAt: now))
    let video = DraftAttachment(
      relativePath: "video.mp4", contentType: "video/mp4", byteCount: 32,
      upload: UploadedMedia(mediaID: "media-2", byteCount: 32, sha256: "bb22", uploadedAt: now))
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "mixed media", attachments: [photo, video]),
      owner: owner)

    let receipt = try await drafts.beginPublication(
      saved, owner: owner, requiresMediaVerification: true)
    #expect(receipt.post == nil)
    #expect(receipt.verificationPending)

    // Confirm remote post ID while mediaVerification is still pending.
    let confirmedPost = PostIdentity(postID: "90071992547409999")
    try await drafts.confirmPublication(receipt, post: confirmedPost, owner: owner)

    let storedPending = try #require(try await drafts.publication(for: saved.id, owner: owner))
    #expect(storedPending.post == confirmedPost)
    #expect(storedPending.verificationPending)

    // Both abandonPublication and acknowledgeUncertainPublication MUST reject once post != nil.
    await #expect(throws: DraftError.changed) {
      _ = try await drafts.abandonPublication(saved.id, attempt: receipt.attempt, owner: owner)
    }
    await #expect(throws: DraftError.changed) {
      _ = try await drafts.acknowledgeUncertainPublication(
        saved.id, attempt: receipt.attempt, owner: owner)
    }

    // Completion MUST still fail while media verification is pending.
    await #expect(throws: DraftPublicationError.unconfirmed) {
      _ = try await drafts.completePublication(receipt, owner: owner)
    }

    // After confirming media verification, abandonPublication still rejects (post != nil), while
    // completePublication succeeds and removes the draft.
    try await drafts.confirmMediaVerification(receipt, owner: owner)
    let storedVerified = try #require(try await drafts.publication(for: saved.id, owner: owner))
    #expect(storedVerified.post == confirmedPost)
    #expect(!storedVerified.verificationPending)

    await #expect(throws: DraftError.changed) {
      _ = try await drafts.abandonPublication(saved.id, attempt: receipt.attempt, owner: owner)
    }

    let removedFiles = try await drafts.completePublication(receipt, owner: owner)
    #expect(Set(removedFiles.map(\.id)) == Set([photo.id, video.id]))
    #expect(try await drafts.draft(saved.id, owner: owner) == nil)
  }
}
