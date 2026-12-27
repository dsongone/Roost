import CoreGraphics
import Foundation
import RoostApplication
import RoostIdentity
import RoostPersistence
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostUI

@MainActor
struct SettingsAndShellFixTests {
  private let account = AccountRef(id: AccountID(userID: "user-a"), sessionGeneration: 1)
  private let otherAccount = AccountRef(id: AccountID(userID: "user-b"), sessionGeneration: 1)

  // MARK: - Translation Settings Doubles (U05-45..U05-49, U05-93, U05-97)

  private actor TranslationDoubles: TranslationConfigurationStoring, TranslationAPIKeyStoring,
    CloudTranslationTesting
  {
    enum StoreError: Error { case loadFailed, saveFailed, keyFailed }

    var configuration: TranslationServiceConfiguration
    var keys: [UUID: String]
    var failLoad = false
    var failConfigSave = false
    var failConfigSaveAfter = Int.max
    var failKeySave = false
    var failKeyRemove = false
    var configSaveCount = 0
    var keyReadCount = 0
    var keySaveCount = 0
    var keyRemoveCount = 0
    var testCalls: [(service: CloudTranslationService, apiKey: String?, target: String)] = []
    private var pausedSaveCount = 0
    private var saveStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var saveReleaseGates: [CheckedContinuation<Void, Never>] = []

    init(
      configuration: TranslationServiceConfiguration = .default,
      keys: [UUID: String] = [:]
    ) {
      self.configuration = configuration
      self.keys = keys
    }

    func setFailLoad(_ value: Bool) { failLoad = value }
    func setFailConfigSave(_ value: Bool) { failConfigSave = value }
    func setFailConfigSaveAfter(_ count: Int) { failConfigSaveAfter = count }
    func setFailKeySave(_ value: Bool) { failKeySave = value }
    func setFailKeyRemove(_ value: Bool) { failKeyRemove = value }
    func pauseNextConfigSaves(_ count: Int) { pausedSaveCount = count }

    func waitForPausedSave() async {
      if !saveReleaseGates.isEmpty { return }
      await withCheckedContinuation { saveStartedWaiters.append($0) }
    }

    func releaseOnePausedSave() {
      guard !saveReleaseGates.isEmpty else { return }
      let gate = saveReleaseGates.removeFirst()
      gate.resume()
    }

    func load() async throws -> TranslationServiceConfiguration {
      if failLoad { throw StoreError.loadFailed }
      return configuration
    }

    func save(_ next: TranslationServiceConfiguration) async throws {
      configSaveCount += 1
      if pausedSaveCount > 0 {
        pausedSaveCount -= 1
        await withCheckedContinuation { continuation in
          saveReleaseGates.append(continuation)
          let waiters = saveStartedWaiters
          saveStartedWaiters = []
          for waiter in waiters { waiter.resume() }
        }
      }
      if failConfigSave || configSaveCount > failConfigSaveAfter {
        throw StoreError.saveFailed
      }
      configuration = next
    }

    func readKey(for serviceID: UUID) async throws -> String? {
      keyReadCount += 1
      return keys[serviceID]
    }

    func saveKey(_ key: String, for serviceID: UUID) async throws {
      keySaveCount += 1
      if failKeySave { throw StoreError.keyFailed }
      keys[serviceID] = key
    }

    func removeKey(for serviceID: UUID) async throws {
      keyRemoveCount += 1
      if failKeyRemove { throw StoreError.keyFailed }
      keys.removeValue(forKey: serviceID)
    }

    func hasKey(for serviceID: UUID) async -> Bool {
      keys[serviceID]?.isEmpty == false
    }

    func testConfiguration(
      _ service: CloudTranslationService,
      apiKey: String?,
      targetLanguage: String
    ) async -> Result<RoostDomain.Translation, PostTranslationError> {
      testCalls.append((service, apiKey, targetLanguage))
      // Mirrors CloudPostTranslator.testConfiguration: nil apiKey reads from keyStore.
      let resolved: String?
      let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
      if let trimmed, !trimmed.isEmpty {
        resolved = trimmed
      } else {
        resolved = try? await readKey(for: service.id)
      }
      guard let resolved, !resolved.isEmpty else {
        return .failure(.missingAPIKey)
      }
      return .success(
        RoostDomain.Translation(
          sourceRevision: "sample", text: "translated:\(resolved)",
          detectedSource: "en", provider: service.providerKey,
          providerDisplayName: service.displayName))
    }
  }

  private func makeService(
    id: UUID = UUID(),
    name: String = "OpenAI",
    baseURL: String = "https://api.openai.com/v1",
    model: String = "gpt-4o-mini",
    authorized: Bool = false
  ) -> CloudTranslationService {
    var service = CloudTranslationService(
      id: id, name: name, kind: .openAICompatible, baseURL: baseURL, model: model)
    if authorized {
      service.authorizedDestination = service.normalizedDestination
    }
    return service
  }

  // MARK: - U05-45 & U05-46

  @Test func translationTestNeverReadsOrSendsOldKeyWhenRemovedOrDestinationChanged() async {
    let service = makeService(authorized: true)
    let doubles = TranslationDoubles(
      configuration: TranslationServiceConfiguration(selection: .x, services: [service]),
      keys: [service.id: "sk-old-secret"])
    let model = TranslationSettingsModel(configStore: doubles, keyStore: doubles, tester: doubles)
    await model.load(includeCacheCounts: false)

    var changedDestination = service
    changedDestination.baseURL = "https://other.example/v1"

    // U05-45: Removing the key and testing against a changed destination must NEVER read or send
    // the old Keychain key.
    await model.testService(
      changedDestination, credentialIntent: .remove, targetLanguage: "zh-Hans")
    #expect(model.testState == .failed(.missingAPIKey))
    #expect(await doubles.keyReadCount == 0)
    #expect(await doubles.testCalls.isEmpty)

    // Changing destination while keeping existing key requires explicit confirmation.
    await model.testService(
      changedDestination, credentialIntent: .keepExisting, targetLanguage: "zh-Hans")
    #expect(model.testState == .failed(.unauthorized))
    #expect(await doubles.keyReadCount == 0)
    #expect(await doubles.testCalls.isEmpty)

    // Whitespace-only replacement never falls back to Keychain.
    await model.testService(
      changedDestination, credentialIntent: .replace("   "), targetLanguage: "zh-Hans")
    #expect(model.testState == .failed(.missingAPIKey))
    #expect(await doubles.keyReadCount == 0)
    #expect(await doubles.testCalls.isEmpty)

    // Typing a new key tests directly against the new destination without reading Keychain.
    await model.testService(
      changedDestination, credentialIntent: .replace(" sk-fresh "), targetLanguage: "zh-Hans")
    if case .succeeded(_, let translated, _, _) = model.testState {
      #expect(translated == "translated:sk-fresh")
    } else {
      Issue.record("Expected test with explicit replacement key to succeed")
    }
    #expect(await doubles.keyReadCount == 0)
    #expect(await doubles.testCalls.count == 1)

    // Explicit confirmation allows reusing stored key on changed destination.
    await model.testService(
      changedDestination, credentialIntent: .keepExisting, targetLanguage: "zh-Hans",
      confirmChangedDestinationKeyReuse: true)
    if case .succeeded(_, let translated, _, _) = model.testState {
      #expect(translated == "translated:sk-old-secret")
    } else {
      Issue.record("Expected confirmed changed-destination test to succeed")
    }
    #expect(await doubles.keyReadCount == 1)
  }

  @Test func credentialDraftTypingNewKeyClearsRemovalAndSavesReplacement() async {
    let service = makeService()
    let doubles = TranslationDoubles(
      configuration: TranslationServiceConfiguration(selection: .x, services: [service]),
      keys: [service.id: "sk-old"])
    let model = TranslationSettingsModel(configStore: doubles, keyStore: doubles, tester: doubles)
    await model.load(includeCacheCounts: false)

    // U05-46: Remove -> whitespace stays remove -> typing a new key replaces removal.
    var draft = TranslationCredentialDraft()
    #expect(draft.intent == .keepExisting)
    #expect(!draft.hasChanges)
    #expect(draft.showsSavedKey(hasPersistedKey: true))

    draft.updateInput("   ")
    #expect(draft.intent == .keepExisting)
    #expect(!draft.hasChanges)

    draft.markRemoved()
    #expect(draft.intent == .remove)
    #expect(draft.hasChanges)
    #expect(!draft.showsSavedKey(hasPersistedKey: true))

    draft.updateInput("   ")
    #expect(draft.intent == .remove)

    draft.updateInput(" sk-brand-new ")
    #expect(draft.intent == .replace("sk-brand-new"))
    #expect(draft.hasChanges)

    let saved = await model.saveService(service, isNew: false, credentialIntent: draft.intent)
    #expect(saved)
    #expect(model.hasKey(for: service.id))
    #expect(await doubles.keys[service.id] == "sk-brand-new")
    #expect(await doubles.keyRemoveCount == 0)
    #expect(await doubles.keySaveCount == 1)

    // Explicit remove-only deletes the key cleanly.
    var removeDraft = TranslationCredentialDraft()
    removeDraft.markRemoved()
    let removed = await model.saveService(
      service, isNew: false, credentialIntent: removeDraft.intent)
    #expect(removed)
    #expect(!model.hasKey(for: service.id))
    #expect(await doubles.keys[service.id] == nil)
  }

  // MARK: - U05-47

  @Test func translationMutationsBlockedWhenLoadFailedUntilRetrySucceeds() async {
    let existing = makeService(name: "Existing", authorized: true)
    let doubles = TranslationDoubles(
      configuration: TranslationServiceConfiguration(selection: .x, services: [existing]),
      keys: [existing.id: "sk-existing"])
    await doubles.setFailLoad(true)

    let model = TranslationSettingsModel(configStore: doubles, keyStore: doubles, tester: doubles)
    await model.load(includeCacheCounts: false)
    #expect(model.loadState == .failed)

    let added = makeService(name: "New")
    #expect(
      await model.saveService(added, isNew: true, credentialIntent: .replace("sk-new")) == false)
    #expect(await model.deleteService(existing.id) == false)
    #expect(await model.revokeAuthorization(existing.id) == false)
    #expect(await model.authorizeService(existing.id) == false)
    #expect(await model.select(.x) == false)
    #expect(await doubles.configSaveCount == 0)
    #expect(await doubles.configuration.services.map(\.id) == [existing.id])
    #expect(await doubles.keys[existing.id] == "sk-existing")

    // Retry load recovers and restores full existing registry.
    await doubles.setFailLoad(false)
    await model.load(includeCacheCounts: false)
    #expect(model.loadState == .ready)
    #expect(model.configuration.services.map(\.id) == [existing.id])
    #expect(await model.saveService(added, isNew: true, credentialIntent: .replace("sk-new")))
    #expect(model.configuration.services.map(\.id) == [existing.id, added.id])
  }

  // MARK: - U05-48

  @Test func translationSaveAndDeleteRollBackAndKeepStoresConsistentOnFailure() async {
    let service = makeService(name: "Primary", baseURL: "https://old.example/v1", authorized: true)
    let doubles = TranslationDoubles(
      configuration: TranslationServiceConfiguration(selection: .x, services: [service]),
      keys: [service.id: "sk-old"])
    let model = TranslationSettingsModel(configStore: doubles, keyStore: doubles, tester: doubles)
    await model.load(includeCacheCounts: false)

    // 1) Config write fails on edit + key replacement: Keychain is never modified.
    await doubles.setFailConfigSave(true)
    var edited = service
    edited.baseURL = "https://new.example/v1"
    #expect(
      await model.saveService(edited, isNew: false, credentialIntent: .replace("sk-new")) == false)
    #expect(model.writeFailed)
    #expect(await doubles.configuration.services.first?.baseURL == "https://old.example/v1")
    #expect(await doubles.keys[service.id] == "sk-old")

    // 2) Config write fails on clear key or delete: Keychain keeps existing key.
    #expect(await model.saveService(service, isNew: false, credentialIntent: .remove) == false)
    #expect(await doubles.keys[service.id] == "sk-old")
    #expect(await model.deleteService(service.id) == false)
    #expect(await doubles.keys[service.id] == "sk-old")

    // 3) Config write fails on adding new service: no orphan key created.
    let fresh = makeService(name: "Orphan")
    #expect(
      await model.saveService(fresh, isNew: true, credentialIntent: .replace("sk-orphan")) == false)
    #expect(await doubles.keys[fresh.id] == nil)

    // 4) Keychain write fails AFTER config save succeeds: config rolls back cleanly.
    await doubles.setFailConfigSave(false)
    await doubles.setFailKeySave(true)
    #expect(
      await model.saveService(edited, isNew: false, credentialIntent: .replace("sk-new")) == false)
    #expect(model.loadState == .ready)
    #expect(await doubles.configuration.services.first?.baseURL == "https://old.example/v1")
    #expect(await doubles.keys[service.id] == "sk-old")

    // 5) Keychain remove fails AFTER delete config save succeeds: config rolls back cleanly.
    await doubles.setFailKeySave(false)
    await doubles.setFailKeyRemove(true)
    #expect(await model.deleteService(service.id) == false)
    #expect(model.loadState == .ready)
    #expect(await doubles.configuration.services.map(\.id) == [service.id])
    #expect(await doubles.keys[service.id] == "sk-old")

    // 6) Unrecoverable double failure (Keychain fails AND config rollback fails) revokes
    //    in-memory authorization and blocks further mutations until reloaded.
    await doubles.setFailKeyRemove(false)
    await doubles.setFailKeySave(true)
    let savesSoFar = await doubles.configSaveCount
    await doubles.setFailConfigSaveAfter(savesSoFar + 1)
    #expect(
      await model.saveService(edited, isNew: false, credentialIntent: .replace("sk-new")) == false)
    #expect(model.loadState == .failed)
    #expect(model.configuration.services.first?.authorizedDestination == nil)
  }

  // MARK: - U05-49

  @Test func overlappingTranslationRevocationsSerializeWithoutRestoringFirst() async {
    let serviceA = makeService(name: "A", authorized: true)
    let serviceB = makeService(name: "B", authorized: true)
    let doubles = TranslationDoubles(
      configuration: TranslationServiceConfiguration(
        selection: .x, services: [serviceA, serviceB]),
      keys: [serviceA.id: "sk-a", serviceB.id: "sk-b"])
    let model = TranslationSettingsModel(configStore: doubles, keyStore: doubles, tester: doubles)
    await model.load(includeCacheCounts: false)

    await doubles.pauseNextConfigSaves(1)
    let revokeA = Task { await model.revokeAuthorization(serviceA.id) }
    await doubles.waitForPausedSave()
    let revokeB = Task { await model.revokeAuthorization(serviceB.id) }
    await Task.yield()

    await doubles.releaseOnePausedSave()
    let resultA = await revokeA.value
    let resultB = await revokeB.value

    #expect(resultA && resultB)
    let persisted = await doubles.configuration.services
    #expect(persisted.map(\.isAuthorizedForCurrentDestination) == [false, false])
    #expect(
      model.configuration.services.map(\.isAuthorizedForCurrentDestination) == [false, false])

    // Interleaved delete + revoke never resurrects the deleted service.
    await doubles.pauseNextConfigSaves(1)
    let deleteA = Task { await model.deleteService(serviceA.id) }
    await doubles.waitForPausedSave()
    let lateRevokeA = Task { await model.revokeAuthorization(serviceA.id) }
    await Task.yield()
    await doubles.releaseOnePausedSave()
    #expect(await deleteA.value == true)
    #expect(await lateRevokeA.value == false)
    #expect(await doubles.configuration.services.map(\.id) == [serviceB.id])
  }

  // MARK: - U05-93 & U05-97

  @Test func staleEditorSnapshotPreservesRevocationAndNeverResurrectsDeletedService() async {
    let original = makeService(name: "Alpha", authorized: true)
    let doubles = TranslationDoubles(
      configuration: TranslationServiceConfiguration(selection: .x, services: [original]),
      keys: [original.id: "sk-alpha"])
    let model = TranslationSettingsModel(configStore: doubles, keyStore: doubles, tester: doubles)
    await model.load(includeCacheCounts: false)

    // Snapshot copied when editor opened in Window A (carries authorizedDestination != nil).
    var staleSnapshot = original
    #expect(staleSnapshot.isAuthorizedForCurrentDestination)

    // Window B revokes authorization.
    #expect(await model.revokeAuthorization(original.id))
    #expect(model.configuration.services.first?.isAuthorizedForCurrentDestination == false)

    // Window A renames and saves from the stale snapshot.
    staleSnapshot.name = "Alpha Renamed"
    #expect(
      await model.saveService(staleSnapshot, isNew: false, credentialIntent: .keepExisting))
    #expect(model.configuration.services.first?.name == "Alpha Renamed")
    #expect(model.configuration.services.first?.isAuthorizedForCurrentDestination == false)
    #expect(await doubles.configuration.services.first?.isAuthorizedForCurrentDestination == false)

    // Window B deletes the service; Window A saving from stale snapshot must NOT resurrect it.
    #expect(await model.deleteService(original.id))
    #expect(model.configuration.services.isEmpty)
    staleSnapshot.name = "Ghost"
    #expect(
      await model.saveService(staleSnapshot, isNew: false, credentialIntent: .keepExisting)
        == false)
    #expect(model.writeFailed)
    #expect(model.configuration.services.isEmpty)
    #expect(await doubles.configuration.services.isEmpty)
  }

  @Test func translationEditorStoresOpenedSnapshotInStateRatherThanReinitializingUUID() {
    let doubles = TranslationDoubles()
    let model = TranslationSettingsModel(configStore: doubles, keyStore: doubles, tester: doubles)
    let prefs = PreferencesModel(store: StubPreferenceStore())
    let view = TranslationServiceEditorView(preferences: prefs, translation: model, existing: nil)

    // U05-97: `opened` must be stored in `@State` (property `_opened`), never as a plain `let`
    // that would get a fresh UUID on parent body redraws while `@State` retains the original ID.
    let children = Dictionary(
      uniqueKeysWithValues: Mirror(reflecting: view).children.compactMap { child in
        child.label.map { ($0, String(describing: type(of: child.value))) }
      })
    #expect(children["_opened"]?.contains("State<CloudTranslationService>") == true)
    #expect(children["opened"] == nil)
    #expect(children["_serviceID"] == nil)
  }

  private struct StubPreferenceStore: PreferenceStoring {
    func synchronize(_ owner: AccountRef) async {}
    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      PreferenceSnapshot(scope: scope, values: [:])
    }
    func write(
      _ value: String, key: RoostDomain.PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      PreferenceSnapshot(scope: scope, values: [:])
    }
  }

  // MARK: - U05-58 (FilterRulesModel concurrent remove + update)

  private actor FilterStoreDouble: FilterRuleStoring {
    var local: [FilterRule] = []
    var bundles: [VerifiedFilterBundle]
    var keywords: [KeywordFilterScope: KeywordFilterList] = [:]
    var saveBundleCount = 0
    var failRemove = false
    private var pauseRemove = false
    private var removeStarted: CheckedContinuation<Void, Never>?
    private var removeGate: CheckedContinuation<Void, Never>?

    init(bundles: [VerifiedFilterBundle]) {
      self.bundles = bundles
    }

    func setPauseRemove(_ value: Bool) { pauseRemove = value }
    func setFailRemove(_ value: Bool) { failRemove = value }

    func waitForRemoveStart() async {
      if removeGate != nil { return }
      await withCheckedContinuation { removeStarted = $0 }
    }

    func releaseRemove() {
      removeGate?.resume()
      removeGate = nil
    }

    func read(owner: AccountRef) async throws -> StoredFilterRules {
      StoredFilterRules(
        local: local, bundles: bundles, unreadableSources: [], keywords: keywords)
    }
    func saveLocal(_ rules: [FilterRule], owner: AccountRef) async throws {
      local = rules
    }
    func saveBundle(_ bundle: VerifiedFilterBundle, owner: AccountRef) async throws {
      saveBundleCount += 1
      if let idx = bundles.firstIndex(where: {
        $0.manifest.source.id == bundle.manifest.source.id
      }) {
        bundles[idx] = bundle
      } else {
        bundles.append(bundle)
      }
    }
    func removeBundle(_ source: String, owner: AccountRef) async throws {
      if pauseRemove {
        await withCheckedContinuation { continuation in
          removeGate = continuation
          removeStarted?.resume()
          removeStarted = nil
        }
      }
      if failRemove {
        throw NSError(domain: "FilterStoreDouble", code: 1)
      }
      bundles.removeAll { $0.manifest.source.id == source }
    }
    func saveKeywords(
      _ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef
    ) async throws {
      keywords[scope] = list
    }
    func saveHardLabor(_ list: HardLaborFilterList, owner: AccountRef) async throws {}
  }

  private actor FilterListFetcherDouble: FilterRuleListFetching {
    let manifest: FilterRuleBundleManifest
    let bundle: VerifiedFilterBundle
    private var pauseVerify = false
    private var verifyStarted: CheckedContinuation<Void, Never>?
    private var verifyGate: CheckedContinuation<Void, Never>?

    init(manifest: FilterRuleBundleManifest, bundle: VerifiedFilterBundle) {
      self.manifest = manifest
      self.bundle = bundle
    }

    func setPauseVerify(_ value: Bool) { pauseVerify = value }

    func waitForVerifyStart() async {
      if verifyGate != nil { return }
      await withCheckedContinuation { verifyStarted = $0 }
    }

    func releaseVerify() {
      verifyGate?.resume()
      verifyGate = nil
    }

    func pin(_ file: GitHubRuleFile, source: FilterRuleSource) async -> Result<
      FilterRuleBundleManifest, GitHubLookupFailure
    > {
      .success(manifest)
    }

    func verify(_ manifest: FilterRuleBundleManifest, now: Date) async -> Result<
      VerifiedFilterBundle, FilterBundleFailure
    > {
      if pauseVerify {
        await withCheckedContinuation { continuation in
          verifyGate = continuation
          verifyStarted?.resume()
          verifyStarted = nil
        }
      }
      return .success(bundle)
    }
  }

  private func makeFilterBundle(
    file: GitHubRuleFile, version: String, keyword: String
  ) -> VerifiedFilterBundle {
    let source = FilterRuleSource(id: file.sourceID, ordinal: 1)
    let manifest = FilterRuleBundleManifest(
      source: source,
      version: version,
      resources: [],
      github: file)
    let rule = FilterRule(
      id: "rule-\(version)",
      source: source,
      order: 0,
      expression: FilterExpression(kind: .keyword, source: keyword),
      fields: .text,
      action: .hide)
    return VerifiedFilterBundle(manifest: manifest, rules: [rule], verifiedAt: .now)
  }

  private func waitUntil(_ condition: @escaping @MainActor () async -> Bool) async throws {
    for _ in 0..<400 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(await condition())
  }

  @Test func filterRuleListUpdateDuringRemovalNeverResurrectsDeletedBundle() async throws {
    let file = try #require(
      GitHubRuleFile(
        owner: "roost", repository: "rules", path: "list.txt", reference: "main",
        format: .keywordLines))
    let v1 = makeFilterBundle(file: file, version: "1111111", keyword: "spam")
    let v2 = makeFilterBundle(file: file, version: "2222222", keyword: "spam-v2")
    let store = FilterStoreDouble(bundles: [v1])
    let fetcher = FilterListFetcherDouble(manifest: v2.manifest, bundle: v2)

    let model = FilterRulesModel(store: store, lists: fetcher, owner: account)
    try await waitUntil { model.state == .ready }
    #expect(model.bundles.map(\.manifest.source.id) == [file.sourceID])

    // Case 1: Remove starts (paused in store) -> overlapping update is rejected immediately.
    await store.setPauseRemove(true)
    model.removeRuleList(file.sourceID)
    #expect(model.removingListIDs.contains(file.sourceID))
    await store.waitForRemoveStart()

    let concurrentOutcome = await model.updateRuleList(file.sourceID)
    #expect(concurrentOutcome == .discarded)

    await store.releaseRemove()
    try await waitUntil { !model.saving }
    #expect(model.bundles.isEmpty)
    #expect(model.removingListIDs.isEmpty)
    #expect(await store.bundles.isEmpty)
    #expect(await store.saveBundleCount == 0)

    // Case 2: Re-adding explicitly after removal completes succeeds cleanly.
    await store.setPauseRemove(false)
    let readded = await model.addRuleList(file)
    #expect(readded == .added)
    #expect(model.bundles.count == 1)

    // Case 3: Update starts BEFORE remove and finishes verify AFTER remove was queued:
    // the pre-save check on the serialized queue must discard the update without writing.
    let v3 = makeFilterBundle(file: file, version: "3333333", keyword: "spam-v3")
    let fetcher3 = FilterListFetcherDouble(manifest: v3.manifest, bundle: v3)
    await fetcher3.setPauseVerify(true)
    let store2 = FilterStoreDouble(bundles: [v2])
    let model2 = FilterRulesModel(store: store2, lists: fetcher3, owner: account)
    try await waitUntil { model2.state == .ready }

    let updateTask = Task { await model2.updateRuleList(file.sourceID) }
    await fetcher3.waitForVerifyStart()
    await store2.setPauseRemove(true)
    model2.removeRuleList(file.sourceID)
    await store2.waitForRemoveStart()
    await fetcher3.releaseVerify()
    await store2.releaseRemove()

    #expect(await updateTask.value == .discarded)
    try await waitUntil { !model2.saving }
    #expect(model2.bundles.isEmpty)
    #expect(await store2.bundles.isEmpty)
    #expect(await store2.saveBundleCount == 0)

    // Case 4: Failed removal clears removingListIDs so the bundle remains intact and usable.
    let store3 = FilterStoreDouble(bundles: [v1])
    await store3.setFailRemove(true)
    let model3 = FilterRulesModel(store: store3, lists: fetcher, owner: account)
    try await waitUntil { model3.state == .ready }
    model3.removeRuleList(file.sourceID)
    try await waitUntil { !model3.saving }
    #expect(model3.saveFailed)
    #expect(model3.removingListIDs.isEmpty)
    #expect(model3.bundles.count == 1)
  }

  // MARK: - U02-46, U02-43, U04-02 (PostDisclosure, ReplyPermissions, ProfilePostPin)

  private actor DisclosureManagerDouble: ContentDisclosureManaging {
    var refreshResult: Result<DisclosureSnapshot, any Error>
    var changeResult: Result<DisclosureSnapshot, any Error>
    var changeCount = 0
    private var pauseRefresh = false
    private var refreshStarted: CheckedContinuation<Void, Never>?
    private var refreshGate: CheckedContinuation<Void, Never>?

    init(snapshot: DisclosureSnapshot) {
      refreshResult = .success(snapshot)
      changeResult = .success(snapshot)
    }

    func setRefreshResult(_ result: Result<DisclosureSnapshot, any Error>) {
      refreshResult = result
    }
    func setChangeResult(_ result: Result<DisclosureSnapshot, any Error>) {
      changeResult = result
    }
    func setPauseRefresh(_ value: Bool) { pauseRefresh = value }

    func waitForRefreshStart() async {
      if refreshGate != nil { return }
      await withCheckedContinuation { refreshStarted = $0 }
    }

    func releaseRefresh() {
      refreshGate?.resume()
      refreshGate = nil
    }

    func refreshDisclosure(_ target: PostManagementTarget) async throws -> DisclosureSnapshot {
      if pauseRefresh {
        await withCheckedContinuation { continuation in
          refreshGate = continuation
          refreshStarted?.resume()
          refreshStarted = nil
        }
      }
      return try refreshResult.get()
    }

    func changeDisclosure(
      _ desired: ContentDisclosure, target: PostManagementTarget
    ) async throws -> DisclosureSnapshot {
      changeCount += 1
      return try changeResult.get()
    }
  }

  private actor ReplyPermissionManagerDouble: ReplyPermissionManaging {
    var refreshResult: Result<ReplyPermissionSnapshot, any Error>
    var changeResult: Result<ReplyPermissionSnapshot, any Error>
    var changeCount = 0

    init(snapshot: ReplyPermissionSnapshot) {
      refreshResult = .success(snapshot)
      changeResult = .success(snapshot)
    }

    func setRefreshResult(_ result: Result<ReplyPermissionSnapshot, any Error>) {
      refreshResult = result
    }
    func setChangeResult(_ result: Result<ReplyPermissionSnapshot, any Error>) {
      changeResult = result
    }

    func refresh(_ target: PostManagementTarget) async throws -> ReplyPermissionSnapshot {
      try refreshResult.get()
    }

    func change(
      _ desired: ReplyPermission, target: PostManagementTarget
    ) async throws -> ReplyPermissionSnapshot {
      changeCount += 1
      return try changeResult.get()
    }
  }

  private actor ProfilePinManagerDouble: ProfilePostPinManaging {
    var refreshResult: Result<ProfilePostPinSnapshot, any Error>
    var changeResult: Result<ProfilePostPinSnapshot, any Error>
    var changeCount = 0

    init(snapshot: ProfilePostPinSnapshot) {
      refreshResult = .success(snapshot)
      changeResult = .success(snapshot)
    }

    func setRefreshResult(_ result: Result<ProfilePostPinSnapshot, any Error>) {
      refreshResult = result
    }
    func setChangeResult(_ result: Result<ProfilePostPinSnapshot, any Error>) {
      changeResult = result
    }

    func refresh(_ target: PostManagementTarget) async throws -> ProfilePostPinSnapshot {
      try refreshResult.get()
    }

    func change(_ pinning: Bool, from expected: ProfilePostPinSnapshot) async throws
      -> ProfilePostPinSnapshot
    {
      changeCount += 1
      return try changeResult.get()
    }
  }

  @Test func disclosureEditorDraftNeverSubmitsDefaultFalseBeforeSyncAndPreservesUserEdits() async {
    let target = PostManagementTarget(owner: account, post: PostIdentity(postID: "p-paid"))
    let paidSnapshot = DisclosureSnapshot(
      target: target,
      disclosure: ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false))

    // U02-46: Before syncing with confirmed snapshot, default (false, false) is never treated as
    // an edit and cannot trigger DeleteContentDisclosure.
    var draft = DisclosureEditorDraft(target: target, initialSnapshot: nil)
    #expect(!draft.isSynced)
    #expect(!draft.hasUserEdits)
    #expect(draft.pendingSubmission(against: paidSnapshot) == nil)
    draft.setAI(true)
    #expect(!draft.hasUserEdits)

    // Adopting the confirmed value syncs immediately with zero edits.
    draft.adopt(paidSnapshot)
    #expect(draft.isSynced)
    #expect(draft.paidOn == true)
    #expect(draft.aiOn == false)
    #expect(!draft.hasUserEdits)
    #expect(draft.pendingSubmission(against: paidSnapshot) == nil)

    // Late read arriving after the user toggled a switch must not overwrite the user's edit.
    draft.setAI(true)
    #expect(draft.hasUserEdits)
    draft.adopt(paidSnapshot)
    #expect(draft.aiOn == true)
    #expect(
      draft.pendingSubmission(against: paidSnapshot)
        == ContentDisclosure(paidPromotion: true, aiGeneratedMedia: true))

    // Cached reopen initializes synced immediately without showing false edits.
    let reopened = DisclosureEditorDraft(target: target, initialSnapshot: paidSnapshot)
    #expect(reopened.isSynced)
    #expect(reopened.paidOn == true)
    #expect(!reopened.hasUserEdits)
    #expect(reopened.pendingSubmission(against: paidSnapshot) == nil)

    // Two windows sharing one PostDisclosureModel: Window 2's refresh exits early while pending,
    // then adopts once Window 1 populates values[target.post].
    let manager = DisclosureManagerDouble(snapshot: paidSnapshot)
    await manager.setPauseRefresh(true)
    let model = PostDisclosureModel(manager: manager, owner: account)
    let window1Refresh = Task { await model.refresh(target) }
    await manager.waitForRefreshStart()
    await model.refresh(target)  // Window 2 returns early while pending.
    var window2Draft = DisclosureEditorDraft(
      target: target, initialSnapshot: model.values[target.post])
    #expect(!window2Draft.isSynced)

    await manager.releaseRefresh()
    await window1Refresh.value
    window2Draft.adopt(model.values[target.post])
    #expect(window2Draft.isSynced)
    #expect(window2Draft.paidOn == true)
    #expect(window2Draft.pendingSubmission(against: model.values[target.post]) == nil)
  }

  @Test func disclosureAndReplyModelsPreserveUnknownWriteBarrierAcrossUnavailableRecheck() async {
    let post = PostIdentity(postID: "p-barrier")
    let target = PostManagementTarget(owner: account, post: post)

    // PostDisclosureModel (U02-43)
    let initialDisclosure = DisclosureSnapshot(
      target: target,
      disclosure: ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false))
    let updatedDisclosure = DisclosureSnapshot(
      target: target,
      disclosure: ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false))
    let disclosureManager = DisclosureManagerDouble(snapshot: initialDisclosure)
    let disclosures = PostDisclosureModel(manager: disclosureManager, owner: account)
    await disclosures.refresh(target)

    await disclosureManager.setChangeResult(.failure(PostManagementError.unknown))
    #expect(await disclosures.change(updatedDisclosure.disclosure, target: target) == false)
    #expect(disclosures.isWriteBlocked(for: post))
    #expect(await disclosureManager.changeCount == 1)

    // Recheck failing with .unavailable MUST NOT clear the unknown-write barrier.
    await disclosureManager.setRefreshResult(.failure(PostManagementError.unavailable))
    await disclosures.refresh(target)
    #expect(disclosures.failure(for: post) == .unavailable)
    #expect(disclosures.unconfirmedWrites.contains(post))
    #expect(disclosures.isWriteBlocked(for: post))
    #expect(await disclosures.change(updatedDisclosure.disclosure, target: target) == false)
    #expect(await disclosureManager.changeCount == 1)

    // Post-write successful refresh unlocks writing.
    await disclosureManager.setRefreshResult(.success(initialDisclosure))
    await disclosureManager.setChangeResult(.success(updatedDisclosure))
    await disclosures.refresh(target)
    #expect(!disclosures.isWriteBlocked(for: post))
    #expect(await disclosures.change(updatedDisclosure.disclosure, target: target) == true)
    #expect(await disclosureManager.changeCount == 2)

    // ReplyPermissionsModel (U02-43)
    let initialReply = ReplyPermissionSnapshot(target: target, control: .everyone, canChange: true)
    let updatedReply = ReplyPermissionSnapshot(
      target: target, control: .accountsYouFollow, canChange: true)
    let replyManager = ReplyPermissionManagerDouble(snapshot: initialReply)
    let replies = ReplyPermissionsModel(manager: replyManager, owner: account)
    await replies.refresh(target)

    await replyManager.setChangeResult(.failure(PostManagementError.unknown))
    #expect(await replies.change(.following, target: target) == false)
    #expect(replies.isWriteBlocked(for: post))
    #expect(await replyManager.changeCount == 1)

    await replyManager.setRefreshResult(.failure(PostManagementError.unavailable))
    await replies.refresh(target)
    #expect(replies.failure(for: post) == .unavailable)
    #expect(replies.unconfirmedWrites.contains(post))
    #expect(replies.isWriteBlocked(for: post))
    #expect(await replies.change(.following, target: target) == false)
    #expect(await replyManager.changeCount == 1)

    await replyManager.setRefreshResult(.success(initialReply))
    await replyManager.setChangeResult(.success(updatedReply))
    await replies.refresh(target)
    #expect(!replies.isWriteBlocked(for: post))
    #expect(await replies.change(.following, target: target) == true)
    #expect(await replyManager.changeCount == 2)
  }

  @Test func profilePostPinUnknownWriteBlocksSameAndOtherPostsUntilSuccessfulRecheck() async {
    let postA = PostIdentity(postID: "pin-a")
    let postB = PostIdentity(postID: "pin-b")
    let targetA = PostManagementTarget(owner: account, post: postA)
    let targetB = PostManagementTarget(owner: account, post: postB)

    let snapA = ProfilePostPinSnapshot(target: targetA, pin: .none)
    let snapB = ProfilePostPinSnapshot(target: targetB, pin: .none)
    let manager = ProfilePinManagerDouble(snapshot: snapA)
    let pins = ProfilePostPinModel(manager: manager, owner: account)

    await pins.refresh(targetA)
    await manager.setRefreshResult(.success(snapB))
    await pins.refresh(targetB)

    // Unconfirmed pin write on post A locks writes across ALL posts on this account (U04-02).
    await manager.setChangeResult(.failure(PostManagementError.unconfirmed))
    #expect(await pins.change(true, target: targetA) == false)
    #expect(pins.unconfirmedWrite)
    #expect(pins.isWriteBlocked)
    #expect(pins.failed.contains(postA))
    #expect(await manager.changeCount == 1)

    // Retrying post A or attempting post B before a fresh read is blocked.
    #expect(await pins.change(true, target: targetA) == false)
    #expect(await pins.change(true, target: targetB) == false)
    #expect(await manager.changeCount == 1)

    // Failed recheck keeps the barrier active.
    await manager.setRefreshResult(.failure(PostManagementError.unavailable))
    await pins.refresh(targetA)
    #expect(pins.unconfirmedWrite)
    #expect(await pins.change(true, target: targetA) == false)
    #expect(await manager.changeCount == 1)

    // Successful recheck on post B clears the account-wide barrier and updates all cached posts.
    let confirmedSnapB = ProfilePostPinSnapshot(target: targetB, pin: .none)
    let pinnedSnapB = ProfilePostPinSnapshot(target: targetB, pin: .post(postB))
    await manager.setRefreshResult(.success(confirmedSnapB))
    await manager.setChangeResult(.success(pinnedSnapB))
    await pins.refresh(targetB)
    #expect(!pins.unconfirmedWrite)
    #expect(!pins.isWriteBlocked)
    #expect(pins.failed.isEmpty)
    #expect(await pins.change(true, target: targetB) == true)
    #expect(await manager.changeCount == 2)
  }

  // MARK: - U01-73 (PinningModel without title)

  private actor PinChangerDouble: PinnedTimelinesChanging {
    var pinnedCalls: [PinnedTimelineTarget] = []
    var setPinnedCalls: [[PinnedTimelineTarget]] = []

    func pin(_ target: PinnedTimelineTarget, owner: AccountRef) async throws {
      pinnedCalls.append(target)
    }

    func setPinned(_ targets: [PinnedTimelineTarget], owner: AccountRef) async throws {
      setPinnedCalls.append(targets)
    }
  }

  @Test func untitledCommunityPinTracksTargetAndLocksWholeSetWritesUntilFreshReload() async {
    let changer = PinChangerDouble()
    let model = PinningModel(changer: changer, owner: account)
    let a = PinnedTimelineTarget.list("list-a")
    let b = PinnedTimelineTarget.list("list-b")
    let c = PinnedTimelineTarget.community("comm-c")
    let itemA = PinnedTimelineItem(id: "a", title: "A", route: .list("list-a"))
    let itemB = PinnedTimelineItem(id: "b", title: "B", route: .list("list-b"))
    let itemC = PinnedTimelineItem(id: "c", title: "Community C", route: .community("comm-c"))

    let t0 = ContinuousClock.now
    model.requestFresh(now: t0)
    model.receive(
      [itemA, itemB], owner: account, receipt: TimelineReadReceipt(startedAt: t0, issues: []))
    #expect(model.current && model.complete)

    // Pin community C without title (community detail entry): must record C and invalidate
    // completeness until a fresh read confirms the full set.
    await model.pin(c, owner: account, title: nil)
    #expect(await changer.pinnedCalls == [c])
    #expect(model.isPinned(c))
    #expect(model.targets == [a, b, c])
    #expect(!model.current)
    #expect(!model.complete)

    // Whole-set writes (unpin, reorder, topic pin) must stay locked while reload is pending.
    await model.unpin(a, owner: account)
    #expect(await model.reorder([b, a], basedOn: [a, b], owner: account) == false)
    await model.pin(.tag("topic-1"), owner: account, title: "Topic")
    #expect(await changer.setPinnedCalls.isEmpty)

    // A stale read (started before requestedAt) or a failed read must NOT unlock writes or drop C.
    model.receive(
      [itemA, itemB], owner: account, receipt: TimelineReadReceipt(startedAt: t0, issues: []))
    #expect(model.isPinned(c))
    #expect(!model.current)
    await model.unpin(a, owner: account)
    #expect(await changer.setPinnedCalls.isEmpty)

    model.receive([itemA, itemB], owner: account, receipt: nil, failure: .transport)
    #expect(!model.current)
    await model.unpin(a, owner: account)
    #expect(await changer.setPinnedCalls.isEmpty)

    // Once a fresh complete read arrives, unpinning A preserves C!
    let freshStart = model.requestedAt ?? .now
    model.receive(
      [itemA, itemB, itemC], owner: account,
      receipt: TimelineReadReceipt(startedAt: freshStart, issues: []))
    #expect(model.current && model.complete)
    await model.unpin(a, owner: account)
    #expect(await changer.setPinnedCalls == [[b, c]])
  }

  // MARK: - U01-58 (ListManagementModel uncertain creation)

  private actor OwnedListsDataSource: TimelineDataSource {
    let summaries: [ListSummary]
    let bottomCursor: String?

    init(summaries: [ListSummary], bottomCursor: String?) {
      self.summaries = summaries
      self.bottomCursor = bottomCursor
    }

    func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
      var entries: [TimelineEntry] = summaries.enumerated().map { index, summary in
        TimelineEntry(
          id: EntryIdentity(query: ticket.binding.query, entryID: "list-\(summary.id)"),
          sortIndex: "\(100 - index)",
          content: .item(.list(summary)))
      }
      var cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
      if let bottomCursor {
        let cursor = TimelineCursor(token: bottomCursor)
        cursors[.bottom] = .value(cursor)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: ticket.binding.query, entryID: "cursor-bottom"),
            sortIndex: "0",
            content: .item(.cursor(.bottom, cursor))))
      }
      let batch = NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: ticket.binding.query,
          direction: ticket.direction,
          instructions: [.clear, .add(entries)],
          cursors: cursors),
        issues: [])
      let lease = RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation)
      return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
    }

    func validate(_ lease: RequestLease) async throws {}
  }

  private actor ListManagerDouble: ListManaging {
    var createError: (any Error)?
    var recoverResult: ListSummary?
    var recoverCalls: [String] = []

    init(createError: (any Error)? = nil, recoverResult: ListSummary? = nil) {
      self.createError = createError
      self.recoverResult = recoverResult
    }

    func read(_ list: String, owner: AccountRef) async throws -> ListSummary {
      throw ListManagementError.unavailable
    }
    func create(_ details: ListDetails, owner: AccountRef) async throws -> ListSummary {
      if let createError { throw createError }
      throw ListManagementError.uncertainCreation
    }
    func resumeCreation(owner: AccountRef) async throws -> ListSummary? { nil }
    func recoverCreation(_ list: String, owner: AccountRef) async throws -> ListSummary {
      recoverCalls.append(list)
      if let recoverResult { return recoverResult }
      throw ListManagementError.uncertainCreation
    }
    func update(_ list: String, details: ListDetails, owner: AccountRef) async throws -> ListSummary
    {
      throw ListManagementError.unavailable
    }
    func delete(_ list: String, owner: AccountRef) async throws {}
    func resumeDeletion(_ list: String, owner: AccountRef) async throws -> Bool { false }
    func setMember(
      _ desired: Bool, user: UserIdentity, list: String, owner: AccountRef
    ) async throws -> ListSummary {
      throw ListManagementError.unavailable
    }
  }

  @Test func uncertainListCreationNeverAutoConfirmsFromFirstPageFieldMatch() async throws {
    let details = ListDetails(name: "Reading", description: "Daily", isPrivate: true)
    let olderListA = ListSummary(
      id: "old-list-A", name: "Reading", description: "Daily", isPrivate: true,
      ownerID: account.id.userID)
    let missingPrivacyList = ListSummary(
      id: "nil-privacy", name: "Reading", description: "Daily", isPrivate: nil,
      ownerID: account.id.userID)
    let newlyCreatedB = ListSummary(
      id: "new-list-B", name: "Reading", description: "Daily", isPrivate: true,
      ownerID: account.id.userID)

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: OwnedListsDataSource(
        summaries: [olderListA, missingPrivacyList], bottomCursor: "page-2"))
    let manager = ListManagerDouble(
      createError: ListManagementError.uncertainCreation, recoverResult: newlyCreatedB)
    let model = ListManagementModel(manager: manager, reader: reader, owner: account)

    // Enter uncertain creation state.
    #expect(await model.create(details, owner: account) == nil)
    #expect(model.error == .uncertainCreation)

    // U01-58: Checking owned lists must NEVER auto-confirm onto older list A even when A is the
    // only matching item on page 1. It surfaces matching candidates read-only (excluding nil
    // privacy) and keeps `.uncertainCreation` until the user explicitly recovers by stable ID.
    let autoRecovered = await model.checkOwnedListsForUncertainCreation(
      matching: details, owner: account)
    #expect(autoRecovered == nil)
    #expect(await manager.recoverCalls.isEmpty)
    #expect(model.error == .uncertainCreation)
    #expect(model.uncertainCreationCandidates.map(\.id) == ["old-list-A"])

    // Explicit recovery with user-supplied stable list ID succeeds and clears candidates.
    let explicit = await model.recoverCreation("new-list-B", owner: account)
    #expect(explicit?.id == "new-list-B")
    #expect(await manager.recoverCalls == ["new-list-B"])
    #expect(model.uncertainCreationCandidates.isEmpty)
  }

  // MARK: - U04-01 (ProfileEditorModel)

  private actor ProfileEditorDouble: OwnProfileEditing {
    nonisolated let imagesAvailable = true
    nonisolated let bannerAvailable = true
    nonisolated let removeBannerAvailable = true
    var snapshot: OwnProfileSnapshot
    var receipt: ProfileEditReceipt?
    var failTextSave = false
    var failImageSave = false

    init(snapshot: OwnProfileSnapshot) {
      self.snapshot = snapshot
    }

    func setFailTextSave(_ value: Bool) { failTextSave = value }
    func setFailImageSave(_ value: Bool) { failImageSave = value }

    func read(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot {
      snapshot
    }

    func pending(owner: AccountRef) async throws -> ProfileEditReceipt? {
      receipt
    }

    func save(_ fields: OwnProfileFields, baseline: OwnProfileSnapshot) async throws
      -> ProfileEditResult
    {
      if failTextSave {
        receipt = ProfileEditReceipt(fields: fields, action: .text)
        throw ProfileEditingError.uncertain
      }
      receipt = nil
      snapshot = OwnProfileSnapshot(
        owner: baseline.owner, username: baseline.username, fields: fields,
        birthdate: baseline.birthdate, avatar: baseline.avatar, banner: baseline.banner,
        patch: baseline.patch)
      return ProfileEditResult(snapshot: snapshot, cacheSaved: true)
    }

    func useCurrent(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot {
      receipt = nil
      return snapshot
    }

    func saveImage(_ change: ProfileImageChange, baseline: OwnProfileSnapshot) async throws
      -> ProfileEditResult
    {
      if failImageSave {
        // Real OwnProfileEditing records baseline.fields (old text), never unsaved form text.
        receipt = ProfileEditReceipt(fields: baseline.fields, action: change.action)
        throw ProfileEditingError.uncertain
      }
      receipt = nil
      return ProfileEditResult(snapshot: snapshot, cacheSaved: true)
    }
  }

  @Test func profileEditorPreservesUnsavedTextAcrossUncertainImageOperations() async {
    let baseFields = OwnProfileFields(
      name: "Alice", bio: "Original bio", location: "NYC", website: "https://example.com")
    let snapshot = OwnProfileSnapshot(
      owner: account, username: "alice", fields: baseFields, birthdate: nil,
      avatar: "https://example.com/a.jpg", banner: "https://example.com/b.jpg",
      patch: UserPatch(id: UserIdentity(userID: account.id.userID), fetchedAt: .now))
    let dummyFile = URL(fileURLWithPath: "/tmp/photo.jpg")

    for change in [
      ProfileImageChange.removeBanner,
      .photo(slot: .avatar, file: dummyFile),
      .photo(slot: .banner, file: dummyFile),
    ] {
      let editor = ProfileEditorDouble(snapshot: snapshot)
      await editor.setFailImageSave(true)
      let model = ProfileEditorModel(owner: account, username: "alice", editor: editor)
      await model.load()
      #expect(model.phase == .ready)

      model.fields.bio = "Edited unsaved bio"
      #expect(model.hasUnsavedChanges)

      // U04-01: Uncertain image receipt must NOT drop unsaved-change dismiss protection or text.
      await model.saveImage(change)
      #expect(model.phase == .uncertain)
      #expect(model.pendingReceipt?.action == change.action)
      #expect(model.fields.bio == "Edited unsaved bio")
      #expect(model.hasUnsavedChanges)

      // Reload while image receipt is pending keeps typed text intact.
      await model.load()
      #expect(model.phase == .uncertain)
      #expect(model.fields.bio == "Edited unsaved bio")
      #expect(model.hasUnsavedChanges)

      // Resolving the uncertain image receipt keeps typed text so the user can save it.
      await model.useCurrent()
      #expect(model.phase == .ready)
      #expect(model.fields.bio == "Edited unsaved bio")
      #expect(model.hasUnsavedChanges)
      #expect(model.canSave)
    }

    // Contrast: an uncertain TEXT receipt durably holds the attempted text edit.
    let textEditor = ProfileEditorDouble(snapshot: snapshot)
    await textEditor.setFailTextSave(true)
    let textModel = ProfileEditorModel(owner: account, username: "alice", editor: textEditor)
    await textModel.load()
    textModel.fields.bio = "Saved text intent"
    await textModel.save()
    #expect(textModel.phase == .uncertain)
    #expect(textModel.pendingReceipt?.action == .text)
    #expect(!textModel.hasUnsavedChanges)
    await textModel.useCurrent()
    #expect(textModel.phase == .ready)
    #expect(textModel.fields.bio == "Original bio")
  }

  // MARK: - U04-11 (AccountAvatarModel)

  @Test func accountAvatarModelRemovesWriteOnlyUIImageIcon() throws {
    let model = AccountAvatarModel()
    let labels = Set(Mirror(reflecting: model).children.compactMap(\.label))
    #expect(!labels.contains("icon"))
    #expect(!labels.contains("_icon"))

    let space = CGColorSpaceCreateDeviceRGB()
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let source = try #require(context.makeImage())
    let circular = AccountAvatarModel.circle(source, pixels: 16)
    #expect(circular?.width == 16)
    #expect(circular?.height == 16)
  }

  // MARK: - U06-02 & U07-02 (FollowModel + PostInteractionsModel)

  private actor FollowPerformerDouble: FollowPerforming {
    var calls: [(user: UserIdentity, desired: Bool)] = []
    var shouldFail = false
    private var pauseNext = false
    private var pausedStart: CheckedContinuation<Void, Never>?
    private var pausedGate: CheckedContinuation<Void, Never>?

    func setShouldFail(_ value: Bool) { shouldFail = value }
    func setPauseNext(_ value: Bool) { pauseNext = value }

    func waitForPause() async {
      if pausedGate != nil { return }
      await withCheckedContinuation { pausedStart = $0 }
    }

    func releasePause() {
      pausedGate?.resume()
      pausedGate = nil
    }

    func setFollowing(_ desired: Bool, user: UserIdentity, owner: AccountRef) async throws
      -> MutationOutcome
    {
      calls.append((user, desired))
      if pauseNext {
        pauseNext = false
        await withCheckedContinuation { continuation in
          pausedGate = continuation
          pausedStart?.resume()
          pausedStart = nil
        }
      }
      if shouldFail {
        throw NSError(domain: "FollowPerformerDouble", code: 1)
      }
      return .applied
    }
  }

  private actor PostMutationPerformerDouble: PostMutationPerforming {
    var calls: [(post: PostIdentity, action: PostAction, desired: Bool)] = []
    var outcomeError: (any Error)?

    func setOutcomeError(_ error: (any Error)?) { outcomeError = error }

    func perform(
      _ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef
    ) async throws -> MutationOutcome {
      calls.append((post, action, desired))
      if let outcomeError { throw outcomeError }
      return .applied
    }
  }

  private func makeUser(id: String, username: String, followed: Bool) -> UserRowModel {
    UserRowModel(
      id: UserIdentity(userID: id), name: username, username: username, avatar: nil, bio: nil,
      followers: nil, following: nil, available: true, followed: followed)
  }

  @Test func overlappingUnfollowConfirmationsSubmitSingleFalseNeverFollow() async throws {
    let performer = FollowPerformerDouble()
    await performer.setPauseNext(true)
    let coordinator = FollowCoordinator(store: TimelineStore(), performer: performer)
    let model = FollowModel(coordinator: coordinator)
    let initialUser = makeUser(id: "u-target", username: "target", followed: true)

    // U06-02: Window A confirms unfollow -> paused in performer.
    #expect(model.setFollowing(false, for: initialUser, owner: account) == true)
    await performer.waitForPause()

    // Window B confirms unfollow while A is in flight -> rejected, never toggles to true!
    #expect(model.setFollowing(false, for: initialUser, owner: account) == false)

    await performer.releasePause()
    try await waitUntil { !model.isPending(initialUser, owner: self.account) }

    // Late confirmation after unfollow finished -> still rejected, never sends follow!
    let unfollowedUser = makeUser(id: "u-target", username: "target", followed: false)
    #expect(model.setFollowing(false, for: unfollowedUser, owner: account) == false)

    let calls = await performer.calls
    #expect(calls.count == 1)
    #expect(calls.first?.desired == false)
  }

  @Test func interleavedFollowAndPostFailuresNeverHijackEarlierRetry() async throws {
    // 1) FollowModel (U07-02)
    let followPerformer = FollowPerformerDouble()
    await followPerformer.setShouldFail(true)
    let followCoordinator = FollowCoordinator(store: TimelineStore(), performer: followPerformer)
    let follows = FollowModel(coordinator: followCoordinator)

    let userA = makeUser(id: "u-a", username: "alice", followed: false)
    let userB = makeUser(id: "u-b", username: "bob", followed: false)
    let targetA = FollowTarget(owner: account, user: userA.id)
    let targetB = FollowTarget(owner: account, user: userB.id)

    #expect(follows.setFollowing(true, for: userA, owner: account))
    try await waitUntil { follows.failure == targetA }
    let revA = follows.failureRevision

    // Failure B overwrites global `failure` before A's retry executes.
    #expect(follows.setFollowing(true, for: userB, owner: account))
    try await waitUntil { follows.failure == targetB }
    let revB = follows.failureRevision
    #expect(revB != revA)

    // Retrying A's banner MUST fail closed and MUST NOT write B!
    let hijacked = await follows.retryFailure(
      target: targetA, revision: revA, isCurrent: { true })
    #expect(hijacked == false)
    #expect(follows.failure == targetB)
    #expect(await followPerformer.calls.map(\.user) == [userA.id, userB.id])

    // Retrying B with B's displayed target & revision succeeds.
    await followPerformer.setShouldFail(false)
    let retriedB = await follows.retryFailure(
      target: targetB, revision: revB, isCurrent: { true })
    #expect(retriedB == true)
    try await waitUntil { await followPerformer.calls.count == 3 }
    #expect(await followPerformer.calls.map(\.user) == [userA.id, userB.id, userB.id])

    // 2) PostInteractionsModel (U07-02)
    let postPerformer = PostMutationPerformerDouble()
    await postPerformer.setOutcomeError(NSError(domain: "PostMutationPerformerDouble", code: 1))
    let postCoordinator = PostInteractionCoordinator(
      store: TimelineStore(), performer: postPerformer)
    let interactions = PostInteractionsModel(coordinator: postCoordinator)
    await interactions.synchronize([account])

    let postA = makePost(id: "p-a", handle: "alice")
    let postB = makePost(id: "p-b", handle: "bob")
    let pTargetA = PostInteractionTarget(
      owner: account, post: PostIdentity(postID: "p-a"), action: .like)
    let pTargetB = PostInteractionTarget(
      owner: account, post: PostIdentity(postID: "p-b"), action: .like)

    interactions.toggle(.like, of: postA)
    try await waitUntil { interactions.failure == pTargetA }
    let pRevA = interactions.failureRevision

    interactions.toggle(.like, of: postB)
    try await waitUntil { interactions.failure == pTargetB }
    let pRevB = interactions.failureRevision
    #expect(pRevB != pRevA)

    #expect(
      await interactions.retryFailure(target: pTargetA, revision: pRevA, isCurrent: { true })
        == false)
    #expect(interactions.failure == pTargetB)
    #expect(await postPerformer.calls.map(\.post) == [pTargetA.post, pTargetB.post])

    // Unknown interaction results cannot be retried via retryFailure (only read via checkResult).
    await postPerformer.setOutcomeError(UnansweredIntent(value: true, operation: UUID()))
    let postC = makePost(id: "p-c", handle: "carol")
    let pTargetC = PostInteractionTarget(
      owner: account, post: PostIdentity(postID: "p-c"), action: .like)
    interactions.toggle(.like, of: postC)
    try await waitUntil { interactions.failure == pTargetC }
    let pRevC = interactions.failureRevision
    #expect(
      await interactions.retryFailure(target: pTargetC, revision: pRevC, isCurrent: { true })
        == false)
  }

  // MARK: - U07-56 (ReadingBrowser transition coordinator & fallback recovery)

  @Test func browserPresentationSyncRetriesAcrossDismissalAndClearsStrandedRequests() {
    // Modal dismissing with transitionCoordinator -> attaches coordinator retry.
    #expect(
      BrowserPresentationSync.nextAction(
        hasRequest: true, hasSafari: false, hasWindowPresenter: true,
        presenterTransitioning: true, hasTransitionCoordinator: true, fallbackAttempts: 0)
        == .awaitTransitionCoordinator)

    // Modal dismissing without coordinator -> schedules bounded fallback retry, then clears.
    #expect(
      BrowserPresentationSync.nextAction(
        hasRequest: true, hasSafari: false, hasWindowPresenter: true,
        presenterTransitioning: true, hasTransitionCoordinator: false, fallbackAttempts: 0)
        == .scheduleFallbackRetry)
    #expect(
      BrowserPresentationSync.nextAction(
        hasRequest: true, hasSafari: false, hasWindowPresenter: true,
        presenterTransitioning: true, hasTransitionCoordinator: false,
        fallbackAttempts: BrowserPresentationSync.maxFallbackAttempts)
        == .clearStrandedRequest)

    // Once transition settles -> presents Safari cleanly.
    #expect(
      BrowserPresentationSync.nextAction(
        hasRequest: true, hasSafari: false, hasWindowPresenter: true,
        presenterTransitioning: false, hasTransitionCoordinator: false, fallbackAttempts: 2)
        == .present)

    // No request -> closes; already presented -> keeps open.
    #expect(
      BrowserPresentationSync.nextAction(
        hasRequest: false, hasSafari: true, hasWindowPresenter: true,
        presenterTransitioning: false, hasTransitionCoordinator: false, fallbackAttempts: 0)
        == .close)
    #expect(
      BrowserPresentationSync.nextAction(
        hasRequest: true, hasSafari: true, hasWindowPresenter: true,
        presenterTransitioning: false, hasTransitionCoordinator: false, fallbackAttempts: 0)
        == .alreadyPresented)
  }

  // MARK: - U07-01 (ShareImportGate)

  @Test func shareImportGateBlocksPostWindowsAndNonActiveAccounts() {
    let snapshotA = AccountSessionSnapshot(
      registration: AccountRegistration(id: account.id, loginContextID: UUID()),
      reference: account, status: .ready, diagnostic: nil)
    let snapshotB = AccountSessionSnapshot(
      registration: AccountRegistration(id: otherAccount.id, loginContextID: UUID()),
      reference: otherAccount, status: .ready, diagnostic: nil)
    let session = SessionSnapshot(
      revision: 1, initialized: true,
      accounts: [snapshotA, snapshotB],
      activeAccount: account.id,
      logins: [],
      secondaryActiveAccounts: [otherAccount.id],
      confirmedRemovals: [:],
      chatLockEpochs: [:])

    // Main window displaying active ready account A -> allowed.
    #expect(
      ShareImportGate.canImport(
        account: account, navigationAccount: account, snapshot: session,
        allowsShareImport: true, sceneActive: true))

    // Secondary post window for account B (even before Wave C passes allowsShareImport: false)
    // is blocked because activeAccount is A!
    #expect(
      !ShareImportGate.canImport(
        account: otherAccount, navigationAccount: otherAccount, snapshot: session,
        allowsShareImport: true, sceneActive: true))

    // Secondary post window for account A (with allowsShareImport: false) -> blocked.
    #expect(
      !ShareImportGate.canImport(
        account: account, navigationAccount: account, snapshot: session,
        allowsShareImport: false, sceneActive: true))

    // Inactive scene or stale generation -> blocked.
    #expect(
      !ShareImportGate.canImport(
        account: account, navigationAccount: account, snapshot: session,
        allowsShareImport: true, sceneActive: false))
    let staleA = AccountRef(id: account.id, sessionGeneration: 2)
    #expect(
      !ShareImportGate.canImport(
        account: staleA, navigationAccount: staleA, snapshot: session,
        allowsShareImport: true, sceneActive: true))
  }

  // MARK: - T05-49 (PostReplyBar filtered focal post visibility)

  private func makePost(
    id: String,
    handle: String,
    text: String = "Hello world",
    filtered: FilterNotice? = nil
  ) -> PostRowModel {
    let author = UserRowModel(
      id: UserIdentity(userID: "author-\(handle)"), name: handle, username: handle, avatar: nil,
      bio: nil, followers: nil, following: nil, available: true)
    var post = PostRowModel(
      id: PostIdentity(postID: id), owner: account, revision: 1,
      author: author, text: AttributedString(text), createdAt: nil, counts: [:], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true, language: "en")
    post.filtered = filtered
    return post
  }

  @Test func postReplyBarHidesFilteredFocalPostUntilRevealedAndBlocksPreheatedBypass() throws {
    let focalID = "post-focal"
    let query = QueryIdentity(account: account.id, timeline: .post, owner: focalID)
    let entryID = EntryIdentity(query: query, entryID: "entry-focal")
    let warnNotice = FilterNotice(rule: "r1", source: "local", summary: "spoiler")

    // 1) Normal focal post resolves cleanly.
    let normalPost = makePost(id: focalID, handle: "author_ok")
    let normalRow = TimelineEntryRow(
      id: entryID,
      pinned: false,
      children: [TimelineChildRow(id: "child-focal", content: .post(normalPost))],
      occurrences: [],
      focalChildID: "child-focal")
    let resolvedNormal = PostReplyTarget.focalPost(
      query: query, account: account, rows: [normalRow], focalEntry: entryID,
      rowIndices: [entryID: 0], preheated: nil, filters: .none, revealed: [])
    #expect(PostReplyTarget.resolve(resolvedNormal, canCompose: true)?.handle == "author_ok")

    // 2) Filtered (.warn) focal post stays hidden until revealed on this page.
    let warnedPost = makePost(
      id: focalID, handle: "author_warn", text: "secret spoiler", filtered: warnNotice)
    let warnedRow = TimelineEntryRow(
      id: entryID,
      pinned: false,
      children: [TimelineChildRow(id: "child-focal", content: .post(warnedPost))],
      occurrences: [],
      focalChildID: "child-focal")
    #expect(PostReplyTarget.resolve(warnedPost, canCompose: true) == nil)
    #expect(
      PostReplyTarget.focalPost(
        query: query, account: account, rows: [warnedRow], focalEntry: entryID,
        rowIndices: [entryID: 0], preheated: normalPost, filters: .none, revealed: []) == nil)

    // 3) Once revealed on this page, the reply bar appears for the focal post.
    let revealedPost = PostReplyTarget.focalPost(
      query: query, account: account, rows: [warnedRow], focalEntry: entryID,
      rowIndices: [entryID: 0], preheated: nil, filters: .none, revealed: [focalID])
    #expect(PostReplyTarget.resolve(revealedPost, canCompose: true)?.handle == "author_warn")

    // 4) Hidden focal post (removed from projected rows by .hide rule): MUST NOT fall back to
    //    unfiltered preheated post!
    let replyPost = makePost(id: "reply-1", handle: "replier")
    let replyEntryID = EntryIdentity(query: query, entryID: "entry-reply")
    let replyRow = TimelineEntryRow(
      id: replyEntryID,
      pinned: false,
      children: [TimelineChildRow(id: "reply-1", content: .post(replyPost))],
      occurrences: [])
    #expect(
      PostReplyTarget.focalPost(
        query: query, account: account, rows: [replyRow], focalEntry: nil,
        rowIndices: [replyEntryID: 0], preheated: normalPost, filters: .none, revealed: []) == nil)

    // 5) Empty rows + preheated post matching active filter rule or unsettled filters -> nil.
    let warnRule = FilterRule(
      id: "rule-spoiler",
      source: FilterRuleSource(id: "local", ordinal: 0),
      order: 0,
      expression: FilterExpression(kind: .keyword, source: "spoiler"),
      fields: .text,
      action: .warn)
    let compiled = try FilterRuleSet.compile([warnRule]).get()
    let activeFilters = TimelineFilters(
      account: account.id, revision: 1, rules: compiled, settled: true)
    let preheatedSpoiler = makePost(id: focalID, handle: "author_warn", text: "big spoiler text")
    #expect(
      PostReplyTarget.focalPost(
        query: query, account: account, rows: [], focalEntry: nil, rowIndices: [:],
        preheated: preheatedSpoiler, filters: activeFilters, revealed: []) == nil)

    let unsettled = TimelineFilters(account: account.id, revision: 0, rules: .empty, settled: false)
    #expect(
      PostReplyTarget.focalPost(
        query: query, account: account, rows: [], focalEntry: nil, rowIndices: [:],
        preheated: normalPost, filters: unsettled, revealed: []) == nil)

    // 6) Multi-child row respects focalChildID even if another child in the row is unfiltered.
    let multiRow = TimelineEntryRow(
      id: entryID,
      pinned: false,
      children: [
        TimelineChildRow(id: "child-other", content: .post(normalPost)),
        TimelineChildRow(id: "child-focal", content: .post(warnedPost)),
      ],
      occurrences: [],
      focalChildID: "child-focal")
    #expect(
      PostReplyTarget.focalPost(
        query: query, account: account, rows: [multiRow], focalEntry: entryID,
        rowIndices: [entryID: 0], preheated: nil, filters: .none, revealed: []) == nil)
  }
}
