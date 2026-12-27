import Foundation
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPersistence
import Synchronization
import Testing

@testable import RoostLive
@testable import RoostPlatform

private actor MemorySecretStore: SecretStore {
  private var items: [SecretKey: Data] = [:]

  func read(_ key: SecretKey) async throws -> Data? {
    items[key]
  }

  func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
    guard items[key] == expected else { throw SecretStoreError.changed }
    items[key] = value
  }
}

@MainActor private final class TrackingWebContextStore: WebContextStore {
  private(set) var removed: [UUID] = []
  private var stored: Set<UUID> = []

  func add(_ id: UUID) { stored.insert(id) }

  func remove(_ contextID: UUID) async throws {
    stored.remove(contextID)
    removed.append(contextID)
  }

  func identifiers() async -> [UUID] {
    Array(stored)
  }
}

private actor SyncGate {
  private var arrived = false
  private var released = false
  private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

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

private actor SuspendedTranslatorSource: PostTranslating {
  let gate: SyncGate

  init(gate: SyncGate) {
    self.gate = gate
  }

  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    await gate.pause()
    return Translation(
      sourceRevision: request.textRevision,
      text: "late-cloud-translation",
      detectedSource: "ja",
      provider: request.providerKey)
  }
}

private struct StubWebClientMaterial: WebClientMaterialProviding {
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    WebClientMaterial(
      bearer: "synthetic-bearer",
      sessionUserID: owner.id.userID,
      scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.js")!)
  }

  func discard(_ account: AccountID) async {}
}

private struct StubTransactionStamper: TransactionStamping {
  func header(method: String, url: URL, owner: AccountRef, profile: BrowserProfile) async throws
    -> String
  {
    "synthetic-tx-id"
  }

  func refresh(owner: AccountRef, profile: BrowserProfile) async throws {}
  func discard(_ account: AccountID) async {}
}

private actor RecordingMutedKeywordTransport: HTTPTransport {
  private(set) var sentCount = 0
  private(set) var lastBody: String?

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }

  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    sentCount += 1
    lastBody = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
    let url = try #require(request.url)
    let json =
      #"{"muted_keywords":[{"id":"kw-zwj-1","keyword":"👩‍💻","created_at":"1700000000000","valid_from":"1700000000000","valid_until":null,"mute_surfaces":["home_timeline"],"mute_options":[]}]}"#
    return NetworkResponse(
      url: url, status: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
  }
}

@MainActor struct AccountServiceLifecycleTests {
  private struct Harness {
    let service: AccountService
    let persistence: PersistenceActor
    let webContexts: TrackingWebContextStore
    let root: URL
    let cacheRoot: URL
    let appSupportRoot: ApplicationSupportRoot

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  private func makeHarness() async throws -> Harness {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "RoostAccountServiceTests-\(UUID().uuidString)", isDirectory: true)
    let cacheRoot = root.appendingPathComponent("cache", isDirectory: true)
    let receiptDir = root.appendingPathComponent("receipts", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: receiptDir, withIntermediateDirectories: true)
    let appSupportRoot = try ApplicationSupportRoot.temporaryForTesting(receiptDir)
    let persistence = try await PersistenceActor.open(inMemory: true)
    let webContexts = TrackingWebContextStore()
    let service = AccountService(
      persistence: persistence,
      vault: CredentialVault(store: MemorySecretStore()),
      pointer: ActiveAccountPointer.inMemory(),
      webContexts: webContexts,
      attachments: AttachmentStore(root: root.appendingPathComponent("attachments"), gated: true),
      durableReceipts: DurableAccountReceipts(root: appSupportRoot),
      defaultCacheRoot: cacheRoot)
    try await service.start()
    return Harness(
      service: service, persistence: persistence, webContexts: webContexts,
      root: root, cacheRoot: cacheRoot, appSupportRoot: appSupportRoot)
  }

  private func candidate(userID: String, validCookies: Bool = true) throws -> WebLoginCandidate {
    let profile = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
    let url = try #require(URL(string: "https://x.com/home"))
    let expiry = Date().addingTimeInterval(3_600)
    if validCookies {
      let cookies = try [
        CookieRecord(
          name: "auth_token", value: "synthetic-auth-\(userID)", domain: "x.com", path: "/",
          secure: true, httpOnly: true, expires: expiry),
        CookieRecord(
          name: "ct0", value: "synthetic-ct0-\(userID)", domain: "x.com", path: "/",
          secure: true, httpOnly: false, expires: expiry),
        CookieRecord(
          name: "twid", value: "u=\(userID)", domain: "x.com", path: "/",
          secure: true, httpOnly: false, expires: expiry),
      ]
      return try WebIdentity.candidate(cookies: cookies, profile: profile, at: url)
    }
    // Create a candidate with already-expired cookies so jar authentication fails before journal creation.
    let expired = Date().addingTimeInterval(-3_600)
    let cookies = try [
      CookieRecord(
        name: "auth_token", value: "synthetic-auth-\(userID)", domain: "x.com", path: "/",
        secure: true, httpOnly: true, expires: expired),
      CookieRecord(
        name: "ct0", value: "synthetic-ct0-\(userID)", domain: "x.com", path: "/",
        secure: true, httpOnly: false, expires: expired),
      CookieRecord(
        name: "twid", value: "u=\(userID)", domain: "x.com", path: "/",
        secure: true, httpOnly: false, expires: expired),
    ]
    return try WebIdentity.candidate(
      cookies: cookies, profile: profile, at: url, now: Date().addingTimeInterval(-7_200))
  }

  @Test func overlappingCompleteLoginAndSelectEnforceMutexBeforeFirstSuspend() async throws {
    let harness = try await makeHarness()
    defer { harness.cleanup() }
    let service = harness.service

    // Sign in account A first so we can open two distinct coexisting login leases:
    // one targeted re-login for A, and one untargeted login for B.
    let initialLease = try await service.beginLogin()
    try await service.completeLogin(try candidate(userID: "100001"), lease: initialLease)
    let accountA = AccountID(userID: "100001")

    let leaseRelogin = try await service.beginLogin(target: accountA)
    let leaseNew = try await service.beginLogin(target: nil)
    let candidateA = try candidate(userID: "100001")
    let candidateB = try candidate(userID: "100002")

    // Schedule two `completeLogin` calls back-to-back on MainActor so the second runs while the
    // first is suspended at `await registry.validateLogin(lease)`.
    let firstTask = Task { @MainActor () -> String in
      do {
        try await service.completeLogin(candidateA, lease: leaseRelogin)
        return "ok"
      } catch AccountServiceError.busy {
        return "busy"
      } catch {
        return "other:\(error)"
      }
    }
    let secondTask = Task { @MainActor () -> String in
      do {
        try await service.completeLogin(candidateB, lease: leaseNew)
        return "ok"
      } catch AccountServiceError.busy {
        return "busy"
      } catch {
        return "other:\(error)"
      }
    }

    let outcomes = [await firstTask.value, await secondTask.value]
    #expect(outcomes.sorted() == ["busy", "ok"])
    #expect(!service.isMutating)

    // Interleaving `select` while `completeLogin` is suspended at its first await also returns busy.
    let leaseC = try await service.beginLogin(target: nil)
    let candidateC = try candidate(userID: "100003")
    let loginTask = Task { @MainActor in
      try await service.completeLogin(candidateC, lease: leaseC)
    }
    let selectTask = Task { @MainActor () -> Bool in
      do {
        try await service.select(accountA)
        return false
      } catch AccountServiceError.busy {
        return true
      } catch {
        return false
      }
    }
    try await loginTask.value
    #expect(await selectTask.value == true)
    #expect(!service.isMutating)

    // A superseded lease fails validation and releases `isMutating` cleanly without touching state.
    let supersededLease = try await service.beginLogin(target: accountA)
    await service.endLogin(supersededLease)
    await #expect(throws: SessionError.superseded) {
      try await service.completeLogin(candidateA, lease: supersededLease)
    }
    #expect(!service.isMutating)
    try await service.select(accountA)
    #expect(service.current?.activeAccount == accountA)
  }

  @Test func failedCompleteLoginAfterDeferredEndLoginStillCleansUpWebContext() async throws {
    let harness = try await makeHarness()
    defer { harness.cleanup() }
    let service = harness.service

    let lease = try await service.beginLogin()
    harness.webContexts.add(lease.contextID)
    let expiredCandidate = try candidate(userID: "200001", validCookies: false)

    // Queue `endLogin` right behind `completeLogin` so `endLogin` observes `committingContext`
    // while `completeLogin` is running and defers cleanup; when `completeLogin` fails on expired
    // cookies before creating a journal, the deferred cleanup still removes the web context.
    let completeTask = Task { @MainActor in
      do {
        try await service.completeLogin(expiredCandidate, lease: lease)
        return false
      } catch {
        return true
      }
    }
    let endTask = Task { @MainActor in
      await service.endLogin(lease)
    }
    #expect(await completeTask.value == true)
    await endTask.value
    #expect(!service.isMutating)
    #expect(harness.webContexts.removed.contains(lease.contextID))
  }

  @Test func staleSessionExpirationCannotQuarantineFreshReloginBeforeSnapshotDelivery()
    async throws
  {
    let harness = try await makeHarness()
    defer { harness.cleanup() }
    let service = harness.service

    let initialLease = try await service.beginLogin()
    try await service.completeLogin(try candidate(userID: "300001"), lease: initialLease)
    let account = AccountID(userID: "300001")
    let gen1 = try #require(service.current?.accounts.first { $0.id == account }?.reference)

    // Stop snapshot observation so `service.current` stays pinned on generation 1 while we
    // advance the underlying registry to generation 2 `.ready`, deterministically reproducing
    // delayed MainActor snapshot delivery right after re-login.
    service.observation?.cancel()
    let reloginLease = try await service.registry.beginLogin(target: account)
    let gen2 = try await service.registry.prepareLogin(reloginLease, account: account)
    try await service.registry.completeLogin(
      reloginLease,
      registration: AccountRegistration(id: account, loginContextID: reloginLease.contextID),
      cookieRevision: 2)
    try await service.registry.activateLocalSession(gen2)
    #expect(gen2.sessionGeneration > gen1.sessionGeneration)
    #expect(service.current?.accounts.first { $0.id == account }?.reference == gen1)

    // A late expiration notice for generation 1 must be atomically rejected by SessionRegistry.
    let staleTransitioned = await service.markSessionExpired(
      gen1, failure: .authTokenExpired, reason: .expiredToken)
    #expect(!staleTransitioned)
    #expect(service.restoreFailures[account] == nil)

    let registryState = await service.registry.snapshot()
    #expect(registryState.accounts.first { $0.id == account }?.reference == gen2)
    #expect(registryState.accounts.first { $0.id == account }?.status == .ready)

    // Once generation 2 genuinely expires, it transitions exactly once; duplicates return false.
    let firstTransition = await service.markSessionExpired(
      gen2, failure: .authTokenExpired, reason: .expiredToken)
    #expect(firstTransition)
    #expect(service.restoreFailures[account] == .authTokenExpired)
    #expect(service.sessionStatus(for: account) == .recoverableInvalidSession)

    let duplicateTransition = await service.markSessionExpired(
      gen2, failure: .signInCookiesMissing, reason: .expiredToken)
    #expect(!duplicateTransition)
    #expect(service.restoreFailures[account] == .authTokenExpired)
  }

  @Test func suspendedCloudTranslationNeverWritesBackToSQLiteAfterAccountRemoval() async throws {
    let harness = try await makeHarness()
    defer { harness.cleanup() }
    let service = harness.service

    let lease = try await service.beginLogin()
    try await service.completeLogin(try candidate(userID: "400001"), lease: lease)
    let account = AccountID(userID: "400001")
    let owner = try #require(service.current?.accounts.first { $0.id == account }?.reference)

    let gate = SyncGate()
    let persistentCache = PersistentTranslationCache(root: harness.cacheRoot)
    let translator = SharedPostTranslator(
      source: SuspendedTranslatorSource(gate: gate),
      persistentCache: persistentCache,
      credentialAuthority: service.credentialAuthority)
    service.addAccountRemovalCleanup { removed in
      await translator.removeAccount(removed)
    }

    let request = PostTranslationRequest(
      owner: owner,
      post: PostIdentity(postID: "post-cloud-1"),
      textRevision: "rev-1",
      target: "en",
      sourceText: "こんにちは",
      providerKey: "cloud:00000000-0000-0000-0000-000000000002",
      configurationFingerprint: "cfg-v1")

    let readerTask = Task { try await translator.translate(request) }
    await gate.waitUntilEntered()
    readerTask.cancel()

    // Remove the account completely (including RoostCacheDatabase.removeAccount + clearAccountFence).
    try await service.remove(account)

    // Release the non-cancellable cloud translation AFTER removal and fence clearing completed.
    await gate.release()
    await #expect(throws: PostTranslationError.failed) {
      _ = try await readerTask.value
    }

    #expect(translator.cachedTranslation(for: request) == nil)
    #expect(await persistentCache.read(TranslationCacheKey(request)) == nil)
    #expect(await persistentCache.entryCount() == 0)
  }

  @Test func liveMutedKeywordsAcceptsZWJEmojiAndRejectsControlAndOversizedUTF8BeforeDispatch()
    async throws
  {
    let harness = try await makeHarness()
    defer { harness.cleanup() }
    let service = harness.service

    let lease = try await service.beginLogin()
    try await service.completeLogin(try candidate(userID: "500001"), lease: lease)
    let owner = try #require(
      service.current?.accounts.first { $0.id == AccountID(userID: "500001") }?.reference)

    let transport = RecordingMutedKeywordTransport()
    let pipeline = RequestPipeline(transport: transport, scheduler: try RequestScheduler())
    let context = LiveRequestContext(
      service: service,
      pipeline: pipeline,
      webClient: StubWebClientMaterial(),
      transactions: StubTransactionStamper())
    let journal = MutedKeywordJournal(root: harness.appSupportRoot)
    try journal.synchronize([owner])
    let manager = LiveMutedKeywords(context: context, journal: journal)

    // Invalid keywords (control chars, 141 chars, 16,386 UTF-8 bytes) must be rejected before dispatch.
    let overUTF8 = "\u{00E9}" + String(repeating: "\u{0301}", count: 8_192)
    #expect(overUTF8.count == 1 && overUTF8.utf8.count == 16_386)
    for bad in ["bad\u{0000}word", "line1\nline2", String(repeating: "a", count: 141), overUTF8] {
      let result = await manager.change(
        .create,
        intent: MutedKeywordIntent(
          keyword: bad, surfaces: [.homeTimeline], excludeFollowing: false, duration: .forever),
        target: nil,
        owner: owner)
      #expect(!result.dispatched)
      #expect(await transport.sentCount == 0)
    }

    // ZWJ composite emoji (containing U+200D format scalar) passes BOTH domain and contract checks.
    let zwjResult = await manager.change(
      .create,
      intent: MutedKeywordIntent(
        keyword: "👩‍💻", surfaces: [.homeTimeline], excludeFollowing: false, duration: .forever),
      target: nil,
      owner: owner)
    #expect(zwjResult.dispatched)
    #expect(await transport.sentCount == 1)
    #expect(zwjResult.outcome == .confirmed(.ack))
  }
}
