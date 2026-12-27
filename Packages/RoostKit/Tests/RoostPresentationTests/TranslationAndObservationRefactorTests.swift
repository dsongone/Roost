import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostTestSupport
import RoostText
import Synchronization
import Testing

@testable import RoostUI

#if canImport(UIKit)
  import CoreGraphics
  import SwiftUI
  import UIKit
#endif

@MainActor
struct TranslationAndObservationRefactorTests {
  private let account = AccountRef(id: AccountID(userID: "refactor-user"), sessionGeneration: 1)

  // MARK: - Helpers & Doubles

  private struct StubPreferenceStore: PreferenceStoring {
    let values: [RoostDomain.PreferenceKey: String]
    func synchronize(_ owner: AccountRef) async {}
    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      PreferenceSnapshot(scope: scope, values: values)
    }
    func write(
      _ value: String, key: RoostDomain.PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      throw PreferenceError.wrongScope
    }
  }

  private func makePreferences(_ values: [RoostDomain.PreferenceKey: String] = [:]) async
    -> PreferencesModel
  {
    let prefs = PreferencesModel(store: StubPreferenceStore(values: values))
    await prefs.loadDevice()
    return prefs
  }

  private struct StubTranslationConfigStore: TranslationConfigurationStoring {
    let configuration: TranslationServiceConfiguration
    func load() async throws -> TranslationServiceConfiguration { configuration }
    func save(_ configuration: TranslationServiceConfiguration) async throws {}
  }

  private struct StubTranslationKeyStore: TranslationAPIKeyStoring {
    let keys: [UUID: String]
    func readKey(for serviceID: UUID) async throws -> String? { keys[serviceID] }
    func saveKey(_ key: String, for serviceID: UUID) async throws {}
    func removeKey(for serviceID: UUID) async throws {}
    func hasKey(for serviceID: UUID) async -> Bool { keys[serviceID] != nil }
  }

  private struct StubCloudTranslationTester: CloudTranslationTesting {
    func testConfiguration(
      _ service: CloudTranslationService, apiKey: String?, targetLanguage: String
    ) async -> Result<RoostDomain.Translation, PostTranslationError> {
      .failure(.unavailable)
    }
  }

  private func makePost(
    _ id: String,
    text: String = "The spring flowers are blooming in our garden.",
    language: String? = "en",
    quote: QuoteRowModel? = nil,
    replyTo: PostIdentity? = nil
  ) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: id), owner: account, revision: 1,
      author: nil, text: AttributedString(text), createdAt: nil, counts: [:],
      media: [], quote: quote, repostedBy: nil, article: nil, available: true,
      language: language, replyTo: replyTo)
  }

  private func makeQuote(
    _ id: String,
    text: String = "Quoted words in English for testing.",
    language: String? = "en",
    translatable: Bool? = true
  ) -> QuoteRowModel {
    QuoteRowModel(
      id: PostIdentity(postID: id), author: "Quoted Author", text: AttributedString(text),
      available: true, translatable: translatable, language: language)
  }

  private func makePoll(id: String, selectedChoiceID: String? = nil) -> PostPoll {
    PostPoll(
      id: id,
      choices: [
        PostPoll.Choice(id: "choice1", label: "Yes", votes: 1),
        PostPoll.Choice(id: "choice2", label: "No", votes: 2),
      ],
      endsAt: Date.now.addingTimeInterval(3_600),
      durationMinutes: 60,
      countsAreFinal: false,
      name: "poll2choice_text_only",
      api: "capi://passthrough/1",
      selectedChoiceID: selectedChoiceID,
      selectionIsValid: true)
  }

  private actor StubPollJournal: PollVoteJournaling {
    var receipts: [PollVoteTarget: PollVoteReceipt] = [:]

    func setReceipt(_ receipt: PollVoteReceipt, for target: PollVoteTarget) {
      receipts[target] = receipt
    }

    func receipt(for target: PollVoteTarget) async throws -> PollVoteReceipt? {
      receipts[target]
    }

    func claim(_ choice: PollChoiceID, for target: PollVoteTarget) async throws {
      receipts[target] = PollVoteReceipt(choice: choice, confirmed: false)
    }

    func confirm(_ choice: PollChoiceID, for target: PollVoteTarget) async throws {
      receipts[target] = PollVoteReceipt(choice: choice, confirmed: true)
    }

    func releaseUnsent(_ choice: PollChoiceID, for target: PollVoteTarget) async throws {
      receipts.removeValue(forKey: target)
    }
  }

  private actor StubPollPerformer: PollVotePerforming {
    var shouldFailUnavailable = false

    func setFailUnavailable(_ value: Bool) {
      shouldFailUnavailable = value
    }

    func vote(_ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity, owner: AccountRef)
      async throws -> PostPoll
    {
      if shouldFailUnavailable { throw PollVoteError.unavailable }
      return PostPoll(
        id: poll.id, choices: poll.choices, endsAt: poll.endsAt,
        durationMinutes: poll.durationMinutes, countsAreFinal: poll.countsAreFinal,
        name: poll.name, api: poll.api, selectedChoiceID: choice.rawValue)
    }
  }

  private actor GatedMutationPerformer: PostMutationPerforming {
    private var gate: CheckedContinuation<Void, Never>?
    private var waiting = false
    private var errorToThrow: (any Error)?

    func setError(_ error: (any Error)?) {
      errorToThrow = error
    }

    func waitUntilEntered() async {
      while !waiting { await Task.yield() }
    }

    func release() {
      waiting = false
      let current = gate
      gate = nil
      current?.resume()
    }

    func perform(
      _ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef
    ) async throws -> MutationOutcome {
      waiting = true
      await withCheckedContinuation { continuation in
        gate = continuation
      }
      if let errorToThrow { throw errorToThrow }
      return .applied
    }
  }

  private actor GatedPostDeleter: PostDeleting {
    private var gates: [PostIdentity: CheckedContinuation<Void, Never>] = [:]
    private var entered: Set<PostIdentity> = []

    func waitUntilEntered(_ post: PostIdentity) async {
      while !entered.contains(post) { await Task.yield() }
    }

    func release(_ post: PostIdentity) {
      let current = gates.removeValue(forKey: post)
      current?.resume()
    }

    func delete(_ post: PostIdentity, owner: AccountRef) async throws {
      entered.insert(post)
      await withCheckedContinuation { continuation in
        gates[post] = continuation
      }
    }
  }

  private struct StubPostDeletionSaving: PostDeletionSaving {
    func savePostDeletion(_ post: PostIdentity, owner: AccountRef) async throws {}
  }

  private struct StubReadingHistoryStore: ReadingHistoryStoring {
    func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date) async throws
      -> [ReadingHistoryEntry]
    { [] }
    func read(
      owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
      now: Date
    ) async throws -> ReadingHistoryPage {
      ReadingHistoryPage(entries: [], next: nil, retentionDays: 30, unreadableCount: 0)
    }
    func delete(_ post: PostIdentity?, owner: AccountRef, now: Date) async throws {}
    func setRetention(days: Int, owner: AccountRef, now: Date) async throws {}
  }

  private final class GatedTranslator: PostTranslating, Sendable {
    private struct State: Sendable {
      var started = false
      var cancelled = false
      var continuation:
        CheckedContinuation<Result<RoostDomain.Translation, PostTranslationError>, Never>?
      var immediateResult: RoostDomain.Translation?
    }

    private let state = Mutex(State())

    func setImmediateResult(_ result: RoostDomain.Translation?) {
      state.withLock { $0.immediateResult = result }
    }

    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func waitUntilStarted() async {
      while !state.withLock({ $0.started }) { await Task.yield() }
    }

    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> RoostDomain.Translation
    {
      if let immediate = state.withLock({ $0.immediateResult }) { return immediate }
      state.withLock { $0.started = true }
      let outcome: Result<RoostDomain.Translation, PostTranslationError> =
        await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            let alreadyCancelled = state.withLock { state -> Bool in
              if Task.isCancelled || state.cancelled {
                state.cancelled = true
                return true
              }
              state.continuation = continuation
              return false
            }
            if alreadyCancelled {
              continuation.resume(returning: .failure(.failed))
            }
          }
        } onCancel: {
          let pending = self.state.withLock {
            state -> CheckedContinuation<
              Result<RoostDomain.Translation, PostTranslationError>, Never
            >? in
            state.cancelled = true
            let current = state.continuation
            state.continuation = nil
            return current
          }
          pending?.resume(returning: .failure(.failed))
        }
      switch outcome {
      case .success(let value): return value
      case .failure(let error): throw error
      }
    }
  }

  // MARK: - U02-68: PollVotingModel Per-Poll Observation Isolation

  @Test func pollVotingModelNotifiesOnlyMutatedPollSlot() async throws {
    let store = TimelineStore()
    await store.synchronizeAccount(account)
    let journal = StubPollJournal()
    let performer = StubPollPerformer()
    let coordinator = PollVoteCoordinator(performer: performer, journal: journal, store: store)
    let model = PollVotingModel(coordinator: coordinator)
    await model.synchronize([account], journalAvailable: true)

    let targetA = PollVoteTarget(
      owner: account, post: PostIdentity(postID: "poll-a"), cardURI: "card://a")
    let targetB = PollVoteTarget(
      owner: account, post: PostIdentity(postID: "poll-b"), cardURI: "card://b")
    let targetC = PollVoteTarget(
      owner: account, post: PostIdentity(postID: "poll-c"), cardURI: "card://c")

    await journal.setReceipt(
      PollVoteReceipt(choice: PollChoiceID("choice1"), confirmed: false), for: targetC)

    await model.load(targetA)
    await model.load(targetB)
    await model.load(targetC)
    #expect(model.state(targetA) == .ready)
    #expect(model.state(targetB) == .ready)
    #expect(model.state(targetC) == .uncertain)

    // Mutating poll A (submit -> refused preflight -> unsent) notifies A and not B.
    let changedA = Mutex(false)
    let changedB = Mutex(false)
    withObservationTracking {
      _ = model.state(targetA)
      _ = model.isUnsent(targetA)
      _ = model.isChecking(targetA)
    } onChange: {
      changedA.withLock { $0 = true }
    }
    withObservationTracking {
      _ = model.state(targetB)
      _ = model.isUnsent(targetB)
      _ = model.isChecking(targetB)
    } onChange: {
      changedB.withLock { $0 = true }
    }

    await performer.setFailUnavailable(true)
    let pollAuthor = UserIdentity(userID: "poll-author")
    model.submit("choice1", poll: makePoll(id: "card://a"), target: targetA, author: pollAuthor)
    try await waitForObservation({ model.isUnsent(targetA) }, timeout: .seconds(2))

    #expect(changedA.withLock { $0 })
    #expect(!changedB.withLock { $0 })

    // Read-only checkResult on poll C notifies C's checking/state slots and not B.
    let checkingChangedC = Mutex(false)
    let untouchedB = Mutex(false)
    withObservationTracking {
      _ = model.isChecking(targetC)
      _ = model.state(targetC)
    } onChange: {
      checkingChangedC.withLock { $0 = true }
    }
    withObservationTracking {
      _ = model.isChecking(targetB)
      _ = model.state(targetB)
    } onChange: {
      untouchedB.withLock { $0 = true }
    }

    let refreshedPollC = makePoll(id: "card://c", selectedChoiceID: "choice1")
    model.checkResult(targetC) { refreshedPollC }
    try await waitForObservation(
      { model.state(targetC) == .confirmed("choice1") && !model.isChecking(targetC) },
      timeout: .seconds(2))

    #expect(checkingChangedC.withLock { $0 })
    #expect(!untouchedB.withLock { $0 })
  }

  // MARK: - U02-68: PostInteractionsModel Per-Target Observation Isolation

  @Test func postInteractionsModelNotifiesOnlyMutatedTargetSlot() async throws {
    let store = TimelineStore()
    await store.synchronizeAccount(account)
    let performer = GatedMutationPerformer()
    let coordinator = PostInteractionCoordinator(store: store, performer: performer)
    let model = PostInteractionsModel(coordinator: coordinator)
    await model.synchronize([account])

    let postA = makePost("inter-a")
    let targetA = PostInteractionTarget(
      owner: account, post: PostIdentity(postID: "inter-a"), action: .like)
    let targetB = PostInteractionTarget(
      owner: account, post: PostIdentity(postID: "inter-b"), action: .like)

    let changedA = Mutex(false)
    let changedB = Mutex(false)
    withObservationTracking {
      _ = model.state(targetA)
      _ = model.isChecking(targetA)
    } onChange: {
      changedA.withLock { $0 = true }
    }
    withObservationTracking {
      _ = model.state(targetB)
      _ = model.isChecking(targetB)
    } onChange: {
      changedB.withLock { $0 = true }
    }

    await performer.setError(UnansweredIntent(value: true, operation: UUID()))
    model.toggle(.like, of: postA)
    #expect(model.isPending(.like, of: postA))
    #expect(changedA.withLock { $0 })
    #expect(!changedB.withLock { $0 })

    await performer.waitUntilEntered()
    await performer.release()
    try await waitForObservation({ model.isUnknown(.like, of: postA) }, timeout: .seconds(2))

    // Checking unknown result for target A notifies target A and does not invalidate target B.
    let checkChangedA = Mutex(false)
    let checkChangedB = Mutex(false)
    withObservationTracking {
      _ = model.isChecking(targetA)
    } onChange: {
      checkChangedA.withLock { $0 = true }
    }
    withObservationTracking {
      _ = model.state(targetB)
      _ = model.isChecking(targetB)
    } onChange: {
      checkChangedB.withLock { $0 = true }
    }

    let settled = await model.checkResult(targetA, read: { _ in true })
    #expect(settled)
    #expect(checkChangedA.withLock { $0 })
    #expect(!checkChangedB.withLock { $0 })
  }

  // MARK: - U02-38: PostDeletionModel Per-Post Observation Isolation

  @Test func postDeletionModelNotifiesOnlyPendingPostSlot() async throws {
    let store = TimelineStore()
    await store.synchronizeAccount(account)
    let idA = PostIdentity(postID: "del-a")
    let idB = PostIdentity(postID: "del-b")
    for id in [idA, idB] {
      var patch = PostPatch(id: id)
      patch.author = .value(UserIdentity(userID: account.id.userID))
      var delta = EntityDelta()
      delta.posts = [patch]
      try await store.seedCreatedPost(id, entities: delta, owner: account)
    }

    let deleter = GatedPostDeleter()
    let coordinator = PostDeletionCoordinator(
      store: store, performer: deleter, persistence: StubPostDeletionSaving())
    let model = PostDeletionModel(
      coordinator: coordinator, history: StubReadingHistoryStore(),
      updates: PostManagementUpdates(), owner: account)

    let postA = makePost("del-a")
    let postB = makePost("del-b")

    let changedA = Mutex(false)
    let changedB = Mutex(false)
    withObservationTracking {
      _ = model.isPending(postA)
    } onChange: {
      changedA.withLock { $0 = true }
    }
    withObservationTracking {
      _ = model.isPending(postB)
    } onChange: {
      changedB.withLock { $0 = true }
    }

    let deleteA = Task { try await model.delete(postA) }
    await deleter.waitUntilEntered(idA)
    #expect(model.isPending(postA))
    #expect(!model.isPending(postB))
    #expect(changedA.withLock { $0 })
    #expect(!changedB.withLock { $0 })

    // Completing deletion of A notifies A's slot and never touches B's slot.
    let doneChangedA = Mutex(false)
    let doneChangedB = Mutex(false)
    withObservationTracking {
      _ = model.isPending(postA)
    } onChange: {
      doneChangedA.withLock { $0 = true }
    }
    withObservationTracking {
      _ = model.isPending(postB)
    } onChange: {
      doneChangedB.withLock { $0 = true }
    }

    await deleter.release(idA)
    try await deleteA.value
    #expect(!model.isPending(postA))
    #expect(doneChangedA.withLock { $0 })
    #expect(!doneChangedB.withLock { $0 })

    // Invalidating while B is pending notifies B's slot and does not touch A's slot.
    let deleteB = Task { try? await model.delete(postB) }
    await deleter.waitUntilEntered(idB)
    #expect(model.isPending(postB))

    let invChangedA = Mutex(false)
    let invChangedB = Mutex(false)
    withObservationTracking {
      _ = model.isPending(postA)
    } onChange: {
      invChangedA.withLock { $0 = true }
    }
    withObservationTracking {
      _ = model.isPending(postB)
    } onChange: {
      invChangedB.withLock { $0 = true }
    }

    model.invalidate()
    #expect(invChangedB.withLock { $0 })
    #expect(!invChangedA.withLock { $0 })
    await deleter.release(idB)
    await deleteB.value
  }

  // MARK: - U02-87 & U02-89: Shared Request Assembly & Snapshot Resolution

  @Test func sharedMakeRequestEvaluatesCloudSourceTextLazilyAndPreservesXInvariant() async throws {
    let prefs = await makePreferences([.translationTargetLanguage: "zh-Hans"])
    let postID = PostIdentity(postID: "req-1")

    // X / Strato providers must keep sourceText == nil and never invoke cloudSourceText.
    for selection in [TranslationServiceSelection.x, .strato] {
      var evaluated = false
      let request = PostTranslationSnapshot.makeRequest(
        owner: account, id: postID, revision: "rev-1", service: selection, reply: true,
        preferences: prefs, translationSettings: nil
      ) {
        evaluated = true
        return "should not be evaluated"
      }
      #expect(!evaluated)
      #expect(request.sourceText == nil)
      #expect(request.providerKey == selection.providerKey)
      #expect(request.isReply)
      #expect(
        request.configurationFingerprint
          == TranslationServiceConfiguration.default.fingerprint(for: selection))
    }

    // Cloud provider evaluates cloudSourceText and matches configured fingerprint.
    var service = CloudTranslationService(
      name: "Test Cloud", kind: .openAICompatible, baseURL: "https://api.example.com/v1",
      model: "gpt-test")
    service.authorizedDestination = service.normalizedDestination
    let config = TranslationServiceConfiguration(selection: .cloud(service.id), services: [service])
    let settings = TranslationSettingsModel(
      configStore: StubTranslationConfigStore(configuration: config),
      keyStore: StubTranslationKeyStore(keys: [service.id: "sk-test"]),
      tester: StubCloudTranslationTester())
    await settings.load(includeCacheCounts: false)

    var evaluated = false
    let cloudRequest = PostTranslationSnapshot.makeRequest(
      owner: account, id: postID, revision: "rev-2", service: .cloud(service.id), reply: false,
      preferences: prefs, translationSettings: settings
    ) {
      evaluated = true
      return "Cloud source body"
    }
    #expect(evaluated)
    #expect(cloudRequest.sourceText == "Cloud source body")
    #expect(cloudRequest.providerKey == service.providerKey)
    #expect(cloudRequest.configurationFingerprint == config.fingerprint(for: .cloud(service.id)))
    #expect(!cloudRequest.isReply)
  }

  @Test func postAndQuoteSnapshotsShareRequestPolicyAndCacheRenderedBody() async throws {
    let prefs = await makePreferences([
      .automaticTranslation: "on",
      .autoTranslateTimelinePosts: "on",
      .autoTranslateQuotes: "on",
      .translationTargetLanguage: "zh-Hans",
      .translationSkipLanguages: TranslationSkipLanguages(["ja"]).storedValue,
    ])

    var service = CloudTranslationService(
      name: "Cloud", kind: .openAICompatible, baseURL: "https://api.example.com/v1",
      model: "gpt-test")
    service.authorizedDestination = service.normalizedDestination
    let config = TranslationServiceConfiguration(selection: .cloud(service.id), services: [service])
    let settings = TranslationSettingsModel(
      configStore: StubTranslationConfigStore(configuration: config),
      keyStore: StubTranslationKeyStore(keys: [service.id: "sk-test"]),
      tester: StubCloudTranslationTester())
    await settings.load(includeCacheCounts: false)

    let quote = makeQuote("q-1", text: "Quoted cloud body", language: "en")
    let post = makePost("p-1", text: "Post cloud body", language: "en", quote: quote)

    let postModel = PostTranslationModel()
    let quoteModel = PostTranslationModel()

    // Cloud snapshots produce matching target, providerKey, fingerprint, and populated sourceText.
    let postSnap = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: settings, translation: postModel)
    let quoteSnap = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: account, previewOnly: false, history: false,
      preferences: prefs, translationSettings: settings, translation: quoteModel)

    let postReq = try #require(postSnap.request)
    let quoteReq = try #require(quoteSnap.input.request)
    #expect(postReq.providerKey == service.providerKey)
    #expect(quoteReq.providerKey == service.providerKey)
    #expect(postReq.configurationFingerprint == quoteReq.configurationFingerprint)
    #expect(postReq.target == quoteReq.target)
    #expect(postReq.sourceText == "Post cloud body")
    #expect(quoteReq.sourceText == "Quoted cloud body")

    // Default (X/Strato) askedInput keeps sourceText == nil for both post and quote.
    let xPostAsked = PostTranslationSnapshot.askedInput(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: nil, manual: true)
    let xQuoteAsked = QuoteTranslationSnapshot.askedInput(
      quote: quote, owner: account, previewOnly: false, history: false,
      preferences: prefs, translationSettings: nil, manual: true)
    #expect(xPostAsked.request?.sourceText == nil)
    #expect(xQuoteAsked.request?.sourceText == nil)
    #expect(xPostAsked.request?.providerKey == RoostDomain.Translation.xProvider)
    #expect(xQuoteAsked.request?.providerKey == RoostDomain.Translation.xProvider)

    // AutomaticResolution skips declared skip-languages and marks unknown language pending.
    let skippedQuote = makeQuote("q-ja", text: "日本語のテキスト", language: "ja")
    let skippedSnap = QuoteTranslationSnapshot.resolve(
      quote: skippedQuote, owner: account, previewOnly: false, history: false,
      preferences: prefs, translationSettings: nil, translation: PostTranslationModel())
    #expect(!skippedSnap.input.automatic)
    #expect(skippedSnap.input.pendingLanguageCheck == nil)

    let unknownPost = makePost("p-unk", text: "Unknown declared language text.", language: nil)
    let unknownSnap = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: nil, translation: PostTranslationModel())
    #expect(!unknownSnap.effectiveAutomatic)
    #expect(unknownSnap.input.pendingLanguageCheck != nil)

    // renderedBody caches repeated calls for the same (translation, original) pair.
    let revision = try #require(post.textRevision)
    let translated = RoostDomain.Translation(
      sourceRevision: revision, text: "已翻译文本", detectedSource: "en",
      provider: service.providerKey, providerDisplayName: "Cloud")
    let firstBody = postModel.renderedBody(for: translated, original: nil)
    let secondBody = postModel.renderedBody(for: translated, original: nil)
    #expect(firstBody == secondBody)
    #expect(String(firstBody.text.characters) == "已翻译文本")
  }

  // MARK: - T04-97: PostTranslationTaskController Lifecycle & Model-Switch Semantics

  @Test func translationTaskControllerRunsAndSuspendsCleanly() async throws {
    let prefs = await makePreferences([.translationTargetLanguage: "zh-Hans"])
    let post = makePost("ctrl-run")
    let model = PostTranslationModel()
    let controller = PostTranslationTaskController()
    controller.bind(model, cancelTasks: false)

    let asked = PostTranslationSnapshot.askedInput(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: nil, translation: model)
    let request = try #require(asked.request)
    model.toggle(asked)
    #expect(model.state == .translating)

    let translator = GatedTranslator()
    let expected = RoostDomain.Translation(
      sourceRevision: request.textRevision, text: "译文", detectedSource: "en",
      provider: request.providerKey, providerDisplayName: "X")
    translator.setImmediateResult(expected)

    var updateCount = 0
    controller.sync(
      model: model, input: asked, isVisible: true, translator: translator
    ) {
      updateCount += 1
    }

    try await waitForObservation({ model.state == .translated(expected) }, timeout: .seconds(2))
    #expect(updateCount >= 1)

    // Suspend cancels an in-flight manual translation and resets the model to idle.
    let hangingTranslator = GatedTranslator()
    model.retranslate(asked)
    #expect(model.state == .translating)
    controller.sync(
      model: model, input: asked, isVisible: true, translator: hangingTranslator
    ) {}
    await hangingTranslator.waitUntilStarted()

    controller.suspend()
    #expect(model.state == .idle)
    #expect(model.attempt == nil)
    try await withTestDeadline(.seconds(2)) {
      while !hangingTranslator.isCancelled { await Task.yield() }
    }
    #expect(hangingTranslator.isCancelled)
  }

  @Test func translationTaskControllerCancelTasksLeavesSharedModelUntouched() async throws {
    let prefs = await makePreferences([.translationTargetLanguage: "zh-Hans"])
    let post = makePost("ctrl-deinit")
    let model = PostTranslationModel()
    let controller = PostTranslationTaskController()
    controller.bind(model, cancelTasks: false)

    let asked = PostTranslationSnapshot.askedInput(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: nil, translation: model)
    model.toggle(asked)

    let translator = GatedTranslator()
    controller.sync(model: model, input: asked, isVisible: true, translator: translator) {}
    await translator.waitUntilStarted()

    // Deinit semantics: cancelTasks() cancels tasks without calling model.suspend().
    controller.cancelTasks()
    #expect(model.state == .translating)
    #expect(model.attempt != nil)
    try await withTestDeadline(.seconds(2)) {
      while !translator.isCancelled { await Task.yield() }
    }
    #expect(translator.isCancelled)
  }

  @Test func translationTaskControllerPreservesBodyVsQuoteModelSwitchSemantics() async throws {
    let prefs = await makePreferences([.translationTargetLanguage: "zh-Hans"])
    let post = makePost("ctrl-switch")
    let asked = PostTranslationSnapshot.askedInput(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: nil)

    // 1) Body semantics (`cancelTasks: false`): suspends old model, keeps in-flight task uncancelled
    //    until the next `sync` or explicit cancellation.
    let bodyController = PostTranslationTaskController()
    let bodyModelA = PostTranslationModel()
    let bodyModelB = PostTranslationModel()
    bodyController.bind(bodyModelA, cancelTasks: false)
    bodyModelA.toggle(asked)
    let bodyTranslator = GatedTranslator()
    bodyController.sync(
      model: bodyModelA, input: asked, isVisible: true, translator: bodyTranslator
    ) {}
    await bodyTranslator.waitUntilStarted()

    bodyController.bind(bodyModelB, cancelTasks: false)
    #expect(bodyController.model === bodyModelB)
    #expect(bodyModelA.state == .idle)
    #expect(bodyModelA.attempt == nil)
    // Allow several scheduler turns to prove the old task was NOT cancelled by bind(cancelTasks: false).
    for _ in 0..<5 { await Task.yield() }
    #expect(!bodyTranslator.isCancelled)

    // Syncing bodyModelB while it has no attempt keeps the old task uncancelled (`nil == nil`).
    bodyController.sync(
      model: bodyModelB, input: asked, isVisible: true, translator: bodyTranslator
    ) {}
    for _ in 0..<5 { await Task.yield() }
    #expect(!bodyTranslator.isCancelled)

    // Starting a new attempt on bodyModelB supersedes and cancels the lingering task.
    let secondTranslator = GatedTranslator()
    bodyModelB.toggle(asked)
    bodyController.sync(
      model: bodyModelB, input: asked, isVisible: true, translator: secondTranslator
    ) {}
    try await withTestDeadline(.seconds(2)) {
      while !bodyTranslator.isCancelled { await Task.yield() }
    }
    #expect(bodyTranslator.isCancelled)
    bodyController.cancelTasks()

    // 2) Quote semantics (`cancelTasks: true`): suspends old model AND cancels in-flight task immediately.
    let quoteController = PostTranslationTaskController()
    let quoteModelA = PostTranslationModel()
    let quoteModelB = PostTranslationModel()
    quoteController.bind(quoteModelA, cancelTasks: true)
    quoteModelA.toggle(asked)
    let quoteTranslator = GatedTranslator()
    quoteController.sync(
      model: quoteModelA, input: asked, isVisible: true, translator: quoteTranslator
    ) {}
    await quoteTranslator.waitUntilStarted()

    quoteController.bind(quoteModelB, cancelTasks: true)
    #expect(quoteController.model === quoteModelB)
    #expect(quoteModelA.state == .idle)
    #expect(quoteModelA.attempt == nil)
    try await withTestDeadline(.seconds(2)) {
      while !quoteTranslator.isCancelled { await Task.yield() }
    }
    #expect(quoteTranslator.isCancelled)
  }

  // MARK: - T04-99: TimelineNativePostCell Consolidated Quote Translation Actions

  #if canImport(UIKit)
    @Test func nativeCellQuoteTranslationActionsShareInputAndDispatchDistinctModes() async throws {
      let prefs = await makePreferences([.translationTargetLanguage: "zh-Hans"])
      var envValues = EnvironmentValues()
      envValues.readingServices.preferences = prefs
      let hostedEnv = TimelineHostedEnvironment(
        from: envValues,
        rowState: TimelineRowStateStore(),
        pageVisible: true,
        inlinePlaybackEnabled: false,
        managedConversationRoot: nil,
        replyOrderToken: "",
        dismissPage: {})

      let quote = makeQuote("native-q-1", text: "Hello from a quoted post.")
      let post = makePost("native-p-1", quote: quote)
      let quoteModel = PostTranslationModel()

      let cell = TimelineNativePostCell(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
      cell.post = post
      cell.environment = hostedEnv
      cell.quoteTranslation.bind(quoteModel, cancelTasks: true)

      cell.toggleQuoteTranslation()
      #expect(quoteModel.manualChoice)
      #expect(quoteModel.state == .translating)
      let firstAttempt = try #require(quoteModel.attempt)
      #expect(!firstAttempt.automatic)
      #expect(!firstAttempt.forceRefresh)

      cell.retryQuoteTranslation()
      let retryAttempt = try #require(quoteModel.attempt)
      #expect(retryAttempt.id != firstAttempt.id)
      #expect(retryAttempt.forceRefresh)

      cell.retranslateQuote()
      let retranslateAttempt = try #require(quoteModel.attempt)
      #expect(retranslateAttempt.id != retryAttempt.id)
      #expect(retranslateAttempt.forceRefresh)

      // Toggling while showing hides back to idle.
      cell.toggleQuoteTranslation()
      #expect(quoteModel.state == .idle)
      #expect(quoteModel.attempt == nil)
    }
  #endif
}
