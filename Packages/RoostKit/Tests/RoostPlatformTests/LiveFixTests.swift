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

private actor LiveFixSecretStore: SecretStore {
  private var items: [SecretKey: Data] = [:]

  func read(_ key: SecretKey) async throws -> Data? {
    items[key]
  }

  func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
    guard items[key] == expected else { throw SecretStoreError.changed }
    items[key] = value
  }
}

@MainActor private final class LiveFixWebContextStore: WebContextStore {
  func remove(_ contextID: UUID) async throws {}
  func identifiers() async -> [UUID] { [] }
}

private struct LiveFixWebClientMaterial: WebClientMaterialProviding {
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    WebClientMaterial(
      bearer: "synthetic-bearer",
      sessionUserID: owner.id.userID,
      scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.js")!)
  }

  func discard(_ account: AccountID) async {}
}

private struct LiveFixTransactionStamper: TransactionStamping {
  func header(method: String, url: URL, owner: AccountRef, profile: BrowserProfile) async throws
    -> String
  {
    "synthetic-tx-header"
  }

  func refresh(owner: AccountRef, profile: BrowserProfile) async throws {}
  func discard(_ account: AccountID) async {}
}

private actor ScriptedTransport: HTTPTransport {
  struct RecordedRequest: Sendable {
    let url: URL?
    let method: String?
    let transactionID: String?
  }

  private let handler: @Sendable (URLRequest) async throws -> NetworkResponse
  private(set) var requests: [RecordedRequest] = []

  init(handler: @escaping @Sendable (URLRequest) async throws -> NetworkResponse) {
    self.handler = handler
  }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }

  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    requests.append(
      RecordedRequest(
        url: request.url,
        method: request.httpMethod,
        transactionID: request.value(forHTTPHeaderField: "x-client-transaction-id")))
    return try await handler(request)
  }
}

private actor AsyncGate {
  private var entered = false
  private var released = false
  private var enterWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func pause() async {
    entered = true
    for waiter in enterWaiters { waiter.resume() }
    enterWaiters.removeAll()
    guard !released else { return }
    await withCheckedContinuation { releaseWaiters.append($0) }
  }

  func waitUntilEntered() async {
    guard !entered else { return }
    await withCheckedContinuation { enterWaiters.append($0) }
  }

  func release() {
    released = true
    for waiter in releaseWaiters { waiter.resume() }
    releaseWaiters.removeAll()
  }
}

@MainActor struct LiveFixTests {
  private struct Harness {
    let service: AccountService
    let root: URL
    let appSupportRoot: ApplicationSupportRoot
    let durableReceipts: DurableAccountReceipts
    let owner: AccountRef

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  private func makeHarness(userID: String = "700001") async throws -> Harness {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "RoostLiveFixTests-\(UUID().uuidString)", isDirectory: true)
    let cacheRoot = root.appendingPathComponent("cache", isDirectory: true)
    let receiptDir = root.appendingPathComponent("receipts", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: receiptDir, withIntermediateDirectories: true)
    let appSupportRoot = try ApplicationSupportRoot.temporaryForTesting(receiptDir)
    let durableReceipts = DurableAccountReceipts(root: appSupportRoot)
    let persistence = try await PersistenceActor.open(inMemory: true)
    let service = AccountService(
      persistence: persistence,
      vault: CredentialVault(store: LiveFixSecretStore()),
      pointer: ActiveAccountPointer.inMemory(),
      webContexts: LiveFixWebContextStore(),
      attachments: AttachmentStore(root: root.appendingPathComponent("attachments"), gated: true),
      durableReceipts: durableReceipts,
      defaultCacheRoot: cacheRoot)
    try await service.start()
    let lease = try await service.beginLogin()
    let profile = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
    let url = try #require(URL(string: "https://x.com/home"))
    let expiry = Date().addingTimeInterval(3_600)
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
    try await service.completeLogin(
      try WebIdentity.candidate(cookies: cookies, profile: profile, at: url), lease: lease)
    let owner = try #require(
      service.current?.accounts.first { $0.id == AccountID(userID: userID) }?.reference)
    return Harness(
      service: service, root: root, appSupportRoot: appSupportRoot,
      durableReceipts: durableReceipts, owner: owner)
  }

  // MARK: - L02-45 & L02-46: Typeahead and GIF search fail closed without transaction stamper

  @Test func typeaheadAndGifSearchFailClosedWithoutTransactionsAndStampWhenConfigured()
    async throws
  {
    let harness = try await makeHarness(userID: "700011")
    defer { harness.cleanup() }

    let transport = ScriptedTransport { request in
      let url = try #require(request.url)
      let body: String
      if url.path.contains("typeahead") {
        body = #"{"query":"alice","users":[{"id_str":"42","screen_name":"alice","name":"Alice"}]}"#
      } else {
        body = #"{"data":{"gif_search_slice":{"items":[],"next_cursor":null}}}"#
      }
      return NetworkResponse(
        url: url, status: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
    }
    let pipeline = RequestPipeline(transport: transport, scheduler: try RequestScheduler())

    // Context without transaction stamper (like plainRequests) MUST refuse both endpoints before send.
    let plainContext = LiveRequestContext(
      service: harness.service, pipeline: pipeline,
      webClient: LiveFixWebClientMaterial(), transactions: nil)
    let plainTypeahead = LiveTypeaheadSearch(
      context: plainContext, catalog: ReviewedTypeaheadCatalog())
    let plainGifs = LiveGifSearch(context: plainContext, catalog: ReviewedGifCatalog())

    await #expect(throws: TypeaheadSearchError.unavailable) {
      _ = try await plainTypeahead.typeahead(
        context: .searchBox, text: "alice", owner: harness.owner)
    }
    await #expect(throws: TypeaheadSearchError.unavailable) {
      _ = try await plainGifs.search("cats", cursor: nil, owner: harness.owner)
    }
    #expect(await transport.requests.isEmpty)

    // Context WITH transaction stamper sends and stamps x-client-transaction-id.
    let signedContext = LiveRequestContext(
      service: harness.service, pipeline: pipeline,
      webClient: LiveFixWebClientMaterial(), transactions: LiveFixTransactionStamper())
    let signedTypeahead = LiveTypeaheadSearch(
      context: signedContext, catalog: ReviewedTypeaheadCatalog())
    let results = try await signedTypeahead.typeahead(
      context: .searchBox, text: "alice", owner: harness.owner)
    #expect(results.users.map(\.username) == ["alice"])
    let recorded = await transport.requests
    #expect(recorded.count == 1)
    #expect(recorded.first?.transactionID == "synthetic-tx-header")
  }

  // MARK: - L02-64: WebClientDocument UTF-8 brace scanner resists combining marks after quotes/backslashes

  @Test func webClientDocumentBalancedObjectResistsCombiningMarksAfterQuotesAndBackslashes() throws
  {
    let page =
      #"<html><script>window.__INITIAL_STATE__={"notes":["a\"\u0301{still string}","b\\"#
      + "\u{0301}"
      + #"\"}\"", "c\""#
      + "\u{0301}"
      + #"}"],"session":{"user_id":"888123"},"entities":{"users":{"entities":{"888123":{"name":"Combiner","screen_name":"combiner"}}}},"featureSwitch":{"user":{"config":{"media_async_upload_max_video_size":{"value":256}}}}};window.__META_DATA__={"ignored":true};</script></html>"#

    let identity = try #require(WebClientDocument.sessionIdentity(in: page))
    #expect(identity.userID == "888123")
    #expect(identity.username == "combiner")
    let config = try #require(WebClientDocument.featureConfig(in: page))
    #expect(config.values["media_async_upload_max_video_size"] == .integer(256))
  }

  // MARK: - L01-11: LiveListManagement releases undispatched claim and preserves dispatched claim

  @Test func listCreationReleasesUndispatchedClaimAndPreservesDispatchedClaim() async throws {
    let harness = try await makeHarness(userID: "700022")
    defer { harness.cleanup() }

    let creationJournal = ListCreationJournal(
      root: harness.appSupportRoot, fence: harness.durableReceipts)
    let deletionJournal = ListDeletionJournal(
      root: harness.appSupportRoot, fence: harness.durableReceipts)
    try await creationJournal.synchronize([harness.owner])
    try await deletionJournal.synchronize([harness.owner])

    // 1. Failing BEFORE transport dispatch (expired/broken web client material) releases claim.
    struct BrokenMaterial: WebClientMaterialProviding {
      func material(for owner: AccountRef, profile: BrowserProfile) async throws
        -> WebClientMaterial
      {
        throw WebClientMaterialError.unavailable
      }
      func discard(_ account: AccountID) async {}
    }
    let neverCalledTransport = ScriptedTransport { _ in
      Issue.record("Transport should not be invoked when material lookup fails")
      throw URLError(.cannotConnectToHost)
    }
    let preDispatchContext = LiveRequestContext(
      service: harness.service,
      pipeline: RequestPipeline(
        transport: neverCalledTransport, scheduler: try RequestScheduler()),
      webClient: BrokenMaterial(), transactions: LiveFixTransactionStamper())
    let preManager = LiveListManagement(
      context: preDispatchContext, journal: creationJournal, deletionJournal: deletionJournal)
    let details = ListDetails(name: "Reading List", description: "Test", isPrivate: true)
    do {
      _ = try await preManager.create(details, owner: harness.owner)
      Issue.record("Expected pre-dispatch failure")
    } catch {}
    #expect(try await creationJournal.receipt(owner: harness.owner) == nil)

    // 2. Failing AFTER transport dispatch (network drop mid-response) preserves the durable claim.
    let failingAfterSendTransport = ScriptedTransport { _ in
      throw URLError(.networkConnectionLost)
    }
    let postDispatchContext = LiveRequestContext(
      service: harness.service,
      pipeline: RequestPipeline(
        transport: failingAfterSendTransport, scheduler: try RequestScheduler()),
      webClient: LiveFixWebClientMaterial(), transactions: LiveFixTransactionStamper())
    let postManager = LiveListManagement(
      context: postDispatchContext, journal: creationJournal, deletionJournal: deletionJournal)
    do {
      _ = try await postManager.create(details, owner: harness.owner)
      Issue.record("Expected post-dispatch failure")
    } catch {}
    #expect(await failingAfterSendTransport.requests.count == 1)
    let preserved = try await creationJournal.receipt(owner: harness.owner)
    #expect(preserved?.details == details)
  }

  // MARK: - L02-44 & P02-32: Sensitive media sequence fence & cross-generation reconciliation

  @Test func sensitiveMediaSlowReadCannotSettleNewerWriteAndNewerGenerationReconcilesOldReceipt()
    async throws
  {
    let harness = try await makeHarness(userID: "700033")
    defer { harness.cleanup() }

    let journal = SensitiveSettingsJournal(
      root: harness.appSupportRoot, fence: harness.durableReceipts)
    let slowReadGate = AsyncGate()
    let readCount = Mutex(0)
    let dropWrite = Mutex(true)

    let transport = ScriptedTransport { request in
      let url = try #require(request.url)
      if request.httpMethod == "POST" {
        if dropWrite.withLock({ $0 }) {
          throw URLError(.networkConnectionLost)
        }
        return NetworkResponse(
          url: url, status: 200, headers: ["Content-Type": "application/json"],
          body: Data(#"{"display_sensitive_media":true}"#.utf8))
      }
      if url.path.contains("settings.json") {
        let count = readCount.withLock { value -> Int in
          value += 1
          return value
        }
        if count == 2 {
          await slowReadGate.pause()
        }
        return NetworkResponse(
          url: url, status: 200, headers: ["Content-Type": "application/json"],
          body: Data(#"{"display_sensitive_media":false}"#.utf8))
      }
      let policiesJSON = """
        {"data":{"viewer":{"user_results":{"result":{"__typename":"User","rest_id":"700033","sensitive_media_settings":{"can_user_allow_sensitive_content":true,"sensitive_media_settings":{"view_adult_content":"Warn","view_violent_content":"Warn","view_other_content":"Warn"}}}}}}}
        """
      return NetworkResponse(
        url: url, status: 200, headers: ["Content-Type": "application/json"],
        body: Data(policiesJSON.utf8))
    }
    let pipeline = RequestPipeline(transport: transport, scheduler: try RequestScheduler())
    let context = LiveRequestContext(
      service: harness.service, pipeline: pipeline,
      webClient: LiveFixWebClientMaterial(), transactions: LiveFixTransactionStamper())
    let live = LiveSensitiveMediaSettings(context: context, journal: journal)

    // Warm the baseline cache with read #1.
    let baseline = try await live.read(owner: harness.owner)
    #expect(baseline.displaySensitiveMedia == false)

    // Start slow read #2 and pause it mid-flight BEFORE the write runs.
    let slowReadTask = Task { try await live.read(owner: harness.owner) }
    await slowReadGate.waitUntilEntered()

    // Write fails after dispatch -> leaves an unknown durable receipt in journal.
    let changeResult = await live.change(true, owner: harness.owner)
    #expect(changeResult.outcome == .unknown)
    let unknownReceipt = try #require(try await journal.pending(owner: harness.owner.id))
    #expect(unknownReceipt.phase == .unknown)

    // Release slow read #2 (which started before the write): it MUST NOT settle unknownReceipt.
    await slowReadGate.release()
    _ = try await slowReadTask.value
    let stillPending = try #require(try await journal.pending(owner: harness.owner.id))
    #expect(stillPending.id == unknownReceipt.id)

    // Re-login the same account so sessionGeneration advances to gen2 > gen1.
    let reloginLease = try await harness.service.beginLogin(target: harness.owner.id)
    let profile = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
    let homeURL = try #require(URL(string: "https://x.com/home"))
    let expiry = Date().addingTimeInterval(3_600)
    let cookies = try [
      CookieRecord(
        name: "auth_token", value: "synthetic-auth-700033-v2", domain: "x.com", path: "/",
        secure: true, httpOnly: true, expires: expiry),
      CookieRecord(
        name: "ct0", value: "synthetic-ct0-700033-v2", domain: "x.com", path: "/",
        secure: true, httpOnly: false, expires: expiry),
      CookieRecord(
        name: "twid", value: "u=700033", domain: "x.com", path: "/",
        secure: true, httpOnly: false, expires: expiry),
    ]
    try await harness.service.completeLogin(
      try WebIdentity.candidate(cookies: cookies, profile: profile, at: homeURL),
      lease: reloginLease)
    let gen2 = try #require(
      harness.service.current?.accounts.first { $0.id == harness.owner.id }?.reference)
    #expect(gen2.sessionGeneration > harness.owner.sessionGeneration)

    // A fresh read under gen2 settles gen1's non-in-flight unknown receipt via authorizedBy:.
    _ = try await live.read(owner: gen2)
    #expect(try await journal.pending(owner: gen2.id) == nil)
  }

  // MARK: - P01-01: ListBannerAttempt stages temporary multipart bodies under the removal fence

  @Test func listBannerAttemptStagesTemporaryUnderFenceAndCleansUpOnRemoval() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "RoostListBannerAttempt-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let appSupportRoot = try ApplicationSupportRoot.temporaryForTesting(root)
    let fence = DurableAccountReceipts(root: appSupportRoot)
    let owner = AccountRef(id: AccountID(userID: "700044"), sessionGeneration: 1)
    fence.synchronize([owner], revision: 1)
    let journal = ListBannerJournal(root: appSupportRoot, fence: fence)
    try journal.synchronize([owner])

    let attempt = ListBannerAttempt(
      listID: "list-1", action: .set, owner: owner, journal: journal)
    try attempt.claim()
    let stagedURL = try attempt.stageTemporary(Data("multipart-body".utf8))
    #expect(FileManager.default.fileExists(atPath: stagedURL.path))
    #expect(attempt.receipt.temporaryFiles.count == 1)

    // Revoking admission via beginRemoval rejects any further temporary file staging.
    fence.beginRemoval(owner.id)
    #expect(throws: OwnershipError.superseded) {
      _ = try attempt.stageTemporary(Data("late-body".utf8))
    }

    // Account removal removes the staged multipart subtree cleanly without leaving orphans.
    try fence.removeAccount(owner.id)
    #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
  }
}
