import Foundation
import RoostDomain
import RoostIdentity
import Testing

private actor Gate {
  private var arrived = false
  private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
  private var released = false

  func pause() async {
    arrived = true
    for waiter in arrivalWaiters { waiter.resume() }
    arrivalWaiters.removeAll()
    guard !released else { return }
    await withCheckedContinuation { releaseWaiters.append($0) }
  }

  func waitUntilEntered() async {
    guard !arrived else { return }
    await withCheckedContinuation { arrivalWaiters.append($0) }
  }

  func release() {
    released = true
    for waiter in releaseWaiters { waiter.resume() }
    releaseWaiters.removeAll()
  }
}

/// Simulates a cloud translation provider whose underlying request ignores cooperative cancellation
/// and completes late after the account has already been removed.
private actor SuspendedCloudSource: PostTranslating {
  let gate: Gate
  private let shouldBlock: @Sendable (PostTranslationRequest) -> Bool
  private(set) var calls = 0

  init(
    gate: Gate, shouldBlock: @escaping @Sendable (PostTranslationRequest) -> Bool = { _ in true }
  ) {
    self.gate = gate
    self.shouldBlock = shouldBlock
  }

  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    calls += 1
    if shouldBlock(request) {
      await gate.pause()
    }
    return Translation(
      sourceRevision: request.textRevision,
      text: "translated:\(request.owner.id.userID):g\(request.owner.sessionGeneration)",
      detectedSource: "ja",
      provider: request.providerKey)
  }
}

private actor RecordingTranslationCache: TranslationCaching {
  private var storage: [TranslationCacheKey: Translation] = [:]
  private let readGate: Gate?
  private let writeGate: Gate?
  private(set) var writeCount = 0

  init(readGate: Gate? = nil, writeGate: Gate? = nil) {
    self.readGate = readGate
    self.writeGate = writeGate
  }

  func seed(_ translation: Translation, for key: TranslationCacheKey) {
    storage[key] = translation
  }

  func read(_ key: TranslationCacheKey) async -> Translation? {
    if let readGate { await readGate.pause() }
    return storage[key]
  }

  func write(_ translation: Translation, for key: TranslationCacheKey) async {
    writeCount += 1
    if let writeGate { await writeGate.pause() }
    storage[key] = translation
  }

  func clear(providerKey: String) async {
    storage = storage.filter { $0.key.providerKey != providerKey }
  }

  func clearAll() async {
    storage.removeAll()
  }

  func removeAccount(_ account: AccountID) async {
    storage = storage.filter { $0.key.owner.id != account }
  }

  func storedBytes() async -> Int? { storage.count }

  func entryCount(providerKey: String? = nil) async -> Int {
    guard let providerKey else { return storage.count }
    return storage.keys.filter { $0.providerKey == providerKey }.count
  }

  func contains(account: AccountID) -> Bool {
    storage.keys.contains { $0.owner.id == account }
  }
}

struct SharedPostTranslatorTests {
  private let accountA = AccountID(userID: "synthetic-a")
  private let accountB = AccountID(userID: "synthetic-b")
  private let cloudProvider = "cloud:00000000-0000-0000-0000-000000000001"

  private func request(
    owner: AccountRef, postID: String = "post-1", providerKey: String? = nil
  ) -> PostTranslationRequest {
    PostTranslationRequest(
      owner: owner,
      post: PostIdentity(postID: postID),
      textRevision: "rev-1",
      target: "en",
      sourceText: "こんにちは",
      providerKey: providerKey ?? cloudProvider,
      configurationFingerprint: "cfg-v1")
  }

  @Test func inFlightNonCancellableCloudTranslationNeverWritesBackAfterAccountRemoval()
    async throws
  {
    let gate = Gate()
    let source = SuspendedCloudSource(gate: gate)
    let cache = RecordingTranslationCache()
    let translator = SharedPostTranslator(source: source, persistentCache: cache)

    let ownerAGen1 = AccountRef(id: accountA, sessionGeneration: 1)
    let existingReq = request(owner: ownerAGen1, postID: "post-existing")
    let inFlightReq = request(owner: ownerAGen1, postID: "post-inflight")

    // Seed an already-cached translation for account A so we also verify memory purging.
    await cache.seed(
      Translation(
        sourceRevision: existingReq.textRevision, text: "cached-a", detectedSource: "ja",
        provider: cloudProvider),
      for: TranslationCacheKey(existingReq))
    _ = try await translator.translate(existingReq)
    #expect(translator.cachedTranslation(for: existingReq)?.text == "cached-a")

    // Start a non-cancellable cloud translation, then cancel the caller (as when leaving a page).
    let caller = Task { try await translator.translate(inFlightReq) }
    await gate.waitUntilEntered()
    caller.cancel()

    // Remove account A while the cloud request is still suspended.
    await translator.removeAccount(accountA)
    #expect(translator.cachedTranslation(for: existingReq) == nil)
    #expect(await cache.contains(account: accountA) == false)

    // Let the non-cancellable cloud request finish after removal.
    await gate.release()
    await #expect(throws: PostTranslationError.failed) {
      _ = try await caller.value
    }

    // Neither memory LRU nor persistent cache may contain any entry for account A.
    #expect(translator.cachedTranslation(for: inFlightReq) == nil)
    #expect(translator.cachedTranslation(for: existingReq) == nil)
    #expect(await cache.contains(account: accountA) == false)
    #expect(await cache.writeCount == 0)

    // Stale generation 1 requests arriving late are also rejected.
    await #expect(throws: PostTranslationError.failed) {
      _ = try await translator.translate(inFlightReq)
    }

    // Re-logging in with the same AccountID on generation 2 works normally.
    let ownerAGen2 = AccountRef(id: accountA, sessionGeneration: 2)
    let reloginReq = request(owner: ownerAGen2, postID: "post-inflight")
    let reloginResult = try await translator.translate(reloginReq)
    #expect(reloginResult.text == "translated:synthetic-a:g2")
    #expect(translator.cachedTranslation(for: reloginReq)?.text == "translated:synthetic-a:g2")
  }

  @Test func removeAccountDrainsInFlightDiskWriteBeforeDeletingAccountRows() async throws {
    let writeGate = Gate()
    let source = SuspendedCloudSource(gate: Gate(), shouldBlock: { _ in false })
    let cache = RecordingTranslationCache(writeGate: writeGate)
    let translator = SharedPostTranslator(source: source, persistentCache: cache)

    let ownerA = AccountRef(id: accountA, sessionGeneration: 1)
    let req = request(owner: ownerA, postID: "post-write-race")
    let translateTask = Task { try await translator.translate(req) }
    await writeGate.waitUntilEntered()

    let removeTask = Task { await translator.removeAccount(accountA) }
    // Give removeAccount a chance to suspend awaiting the active write, then release the write.
    await Task.yield()
    await writeGate.release()
    await removeTask.value

    await #expect(throws: PostTranslationError.failed) {
      _ = try await translateTask.value
    }
    #expect(translator.cachedTranslation(for: req) == nil)
    #expect(await cache.contains(account: accountA) == false)
  }

  @Test func removingOneAccountDoesNotDisruptAnotherAccountsConcurrentDiskRead() async throws {
    let readGate = Gate()
    let source = SuspendedCloudSource(gate: Gate(), shouldBlock: { _ in false })
    let cache = RecordingTranslationCache(readGate: readGate)
    let translator = SharedPostTranslator(source: source, persistentCache: cache)

    let ownerA = AccountRef(id: accountA, sessionGeneration: 1)
    let ownerB = AccountRef(id: accountB, sessionGeneration: 1)
    let reqA = request(owner: ownerA, postID: "post-a")
    let reqB = request(owner: ownerB, postID: "post-b")
    let expectedB = Translation(
      sourceRevision: reqB.textRevision, text: "saved-for-b", detectedSource: "ja",
      provider: cloudProvider)
    await cache.seed(expectedB, for: TranslationCacheKey(reqB))

    // Start a disk read for account B and pause inside persistentCache.read.
    let readB = Task { try await translator.translate(reqB) }
    await readGate.waitUntilEntered()

    // Removing account A (and retaining only account B) must NOT bump a global epoch that fails B.
    await translator.removeAccount(accountA)
    await translator.retainAccounts([accountB])
    #expect(translator.cachedTranslation(for: reqA) == nil)

    await readGate.release()
    let resultB = try await readB.value
    #expect(resultB == expectedB)
    #expect(translator.cachedTranslation(for: reqB) == expectedB)
  }

  @Test func credentialAuthorityRemovalFencesWritesEvenBeforeRemoveAccountRuns() async throws {
    let gate = Gate()
    let authority = CredentialRevisionAuthority()
    let ownerA = AccountRef(id: accountA, sessionGeneration: 1)
    authority.record(account: ownerA, revision: 1)

    let source = SuspendedCloudSource(gate: gate)
    let cache = RecordingTranslationCache()
    let translator = SharedPostTranslator(
      source: source, persistentCache: cache, credentialAuthority: authority)

    let req = request(owner: ownerA, postID: "post-fenced")
    let translateTask = Task { try await translator.translate(req) }
    await gate.waitUntilEntered()

    // Synchronous authority removal happens before ReadingEnvironment's async snapshot cleanup.
    authority.removeAccount(accountA)
    await gate.release()

    await #expect(throws: PostTranslationError.failed) {
      _ = try await translateTask.value
    }
    #expect(translator.cachedTranslation(for: req) == nil)
    #expect(await cache.contains(account: accountA) == false)
  }

  @Test func normalizeCodePreservesSubtagsInLowercaseHyphenatedForm() {
    #expect(TranslationSkipLanguages.normalizeCode("zh-Hans-CN") == "zh-hans-cn")
    #expect(TranslationSkipLanguages.normalizeCode("zh_Hans_CN") == "zh-hans-cn")
    #expect(TranslationSkipLanguages.normalizeCode("EN") == "en")
    #expect(TranslationSkipLanguages.normalizeCode("in") == "id")
    #expect(TranslationSkipLanguages.normalizeCode("iw") == "he")
  }
}
