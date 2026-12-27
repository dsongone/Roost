public import Foundation
public import Observation
public import RoostDomain

public enum TranslationTestState: Sendable, Equatable {
  case idle
  case testing
  case succeeded(sample: String, translated: String, detectedSource: String?, providerName: String)
  case failed(PostTranslationError)
}

/// Explicit user intent for a cloud translation service's local Keychain API key.
public nonisolated enum TranslationAPIKeyIntent: Sendable, Equatable {
  /// Leave any existing Keychain API key untouched.
  case keepExisting
  /// Store a new non-empty API key in Keychain (replacing any existing key and clearing removal).
  case replace(String)
  /// Remove any saved Keychain API key for this service.
  case remove
}

/// Manages the global translation service registry, active selection, explicit per-destination
/// authorization, Keychain API key presence, synthetic configuration tests, and per-service cache
/// clearing. Plaintext API keys are never retained in observed state.
@MainActor @Observable
public final class TranslationSettingsModel {
  private(set) var pause: XTranslationQuota.Pause?
  @ObservationIgnored private var pauseTask: Task<Void, Never>?
  package var quota: XTranslationQuota? {
    didSet {
      pauseTask?.cancel()
      guard let pauses = quota?.pauses else { return }
      pauseTask = Task { [weak self] in
        for await pause in pauses {
          guard !Task.isCancelled else { return }
          self?.pause = pause
        }
      }
    }
  }

  func dismissPause(_ value: XTranslationQuota.Pause) {
    if pause == value { pause = nil }
  }

  deinit { pauseTask?.cancel() }
  public private(set) var configuration: TranslationServiceConfiguration = .default
  /// Service IDs that currently have a non-empty API key saved in local Keychain.
  public private(set) var configuredKeyIDs: Set<UUID> = []
  public private(set) var loadState: PreferencesLoadState = .idle
  public private(set) var saving = false
  public private(set) var writeFailed = false
  public private(set) var testState: TranslationTestState = .idle
  public private(set) var cacheEntryCounts: [String: Int] = [:]
  public private(set) var totalCachedEntries: Int = 0
  public private(set) var clearingCache = false

  @ObservationIgnored private let configStore: any TranslationConfigurationStoring
  @ObservationIgnored private let keyStore: any TranslationAPIKeyStoring
  @ObservationIgnored private let tester: any CloudTranslationTesting
  @ObservationIgnored private let clearCacheForProvider: (@Sendable (String) async -> Void)?
  @ObservationIgnored private let clearAllCacheHandler: (@Sendable () async -> Void)?
  @ObservationIgnored private let countCacheEntries: (@Sendable (String?) async -> Int)?
  @ObservationIgnored private var pendingMutationCount = 0
  @ObservationIgnored private var mutationTail: Task<Void, Never>?

  public init(
    configStore: any TranslationConfigurationStoring,
    keyStore: any TranslationAPIKeyStoring,
    tester: any CloudTranslationTesting,
    clearCacheForProvider: (@Sendable (String) async -> Void)? = nil,
    clearAllCache: (@Sendable () async -> Void)? = nil,
    countCacheEntries: (@Sendable (String?) async -> Int)? = nil
  ) {
    self.configStore = configStore
    self.keyStore = keyStore
    self.tester = tester
    self.clearCacheForProvider = clearCacheForProvider
    self.clearAllCacheHandler = clearAllCache
    self.countCacheEntries = countCacheEntries
  }

  public var selectedService: CloudTranslationService? {
    configuration.selectedCloudService
  }

  public var isUsingCloudService: Bool {
    configuration.automatic.isCloud
  }

  public var activeProviderKey: String {
    configuration.effectiveProviderKey
  }

  public var activeConfigurationFingerprint: String {
    configuration.effectiveConfigurationFingerprint
  }

  public var activeProviderDisplayName: String {
    selectedService?.displayName ?? (configuration.automatic == .strato ? "X · Strato" : "X · Grok")
  }

  public func hasKey(for serviceID: UUID) -> Bool {
    configuredKeyIDs.contains(serviceID)
  }

  /// True when the active selection is a cloud service that is valid, has a saved Keychain key,
  /// and is explicitly authorized for its current destination endpoint.
  public var isActiveCloudServiceReadyForAuto: Bool {
    guard let service = selectedService else { return false }
    return service.isValidConfiguration
      && service.isAuthorizedForCurrentDestination
      && configuredKeyIDs.contains(service.id)
  }

  var articleServiceReady: Bool {
    let key = configuration.articleProviderKey
    if key == RoostDomain.Translation.deviceArticleProvider { return true }
    guard let service = configuration.service(forProviderKey: key) else { return false }
    return service.isValidConfiguration && service.isAuthorizedForCurrentDestination
      && hasKey(for: service.id)
  }

  @discardableResult
  func selectArticleService(
    _ selection: ArticleTranslationSelection, authorizing destination: String? = nil
  ) async -> Bool {
    await enqueueMutation {
      guard self.loadState == .ready else { return false }
      var next = self.configuration
      if case .cloud(let id) = selection {
        guard let index = next.services.firstIndex(where: { $0.id == id }),
          next.services[index].isValidConfiguration, self.hasKey(for: id)
        else { return false }
        if let destination {
          guard next.services[index].normalizedDestination == destination else { return false }
          next.services[index].authorizedDestination = destination
        }
        guard next.services[index].isAuthorizedForCurrentDestination else { return false }
      }
      next.articleSelection = selection
      return await self.persistSerialized(next)
    }
  }

  /// Loads persisted non-secret service metadata and Keychain key-presence flags.
  /// Pass `includeCacheCounts: false` on the launch path so reading disk cache shards stays off
  /// cold start; Translation settings refreshes counts on demand.
  public func load(includeCacheCounts: Bool = true) async {
    guard loadState != .loading, pendingMutationCount == 0 else { return }
    loadState = .loading
    do {
      let loaded = try await configStore.load()
      var keyIDs: Set<UUID> = []
      for service in loaded.services {
        if await keyStore.hasKey(for: service.id) {
          keyIDs.insert(service.id)
        }
      }
      configuration = loaded
      configuredKeyIDs = keyIDs
      loadState = .ready
      writeFailed = false
      if includeCacheCounts {
        await refreshCacheCounts()
      }
    } catch {
      loadState = .failed
    }
  }

  public func refreshCacheCounts() async {
    guard let countCacheEntries else { return }
    var counts: [String: Int] = [:]
    counts[RoostDomain.Translation.xProvider] = await countCacheEntries(
      RoostDomain.Translation.xProvider)
    counts[RoostDomain.Translation.stratoProvider] = await countCacheEntries(
      RoostDomain.Translation.stratoProvider)
    counts[RoostDomain.Translation.deviceArticleProvider] = await countCacheEntries(
      RoostDomain.Translation.deviceArticleProvider)
    for service in configuration.services {
      counts[service.providerKey] = await countCacheEntries(service.providerKey)
    }
    cacheEntryCounts = counts
    totalCachedEntries = await countCacheEntries(nil)
  }

  func select(_ value: TranslationServiceSelection, manual: Bool) async {
    _ = await enqueueMutation {
      guard self.loadState == .ready else { return false }
      if case .cloud(let id) = value {
        guard let service = self.configuration.services.first(where: { $0.id == id }),
          service.isAuthorizedForCurrentDestination, service.isValidConfiguration,
          self.hasKey(for: id)
        else { return false }
      }
      var next = self.configuration
      if manual { next.manual = value } else { next.automatic = value }
      return await self.persistSerialized(next)
    }
  }

  /// Selects X or a configured cloud service for posts without automatic cross-provider fallback.
  @discardableResult
  public func select(_ selection: TranslationServiceSelection) async -> Bool {
    await enqueueMutation {
      guard self.loadState == .ready else { return false }
      var next = self.configuration
      if case .cloud(let id) = selection {
        guard next.services.contains(where: { $0.id == id }) else { return false }
      }
      next.selectBoth(selection)
      return await self.persistSerialized(next)
    }
  }

  /// Adds a new cloud service or updates an existing one.
  ///
  /// For updates (`isNew == false`), authorization is reconciled strictly against the latest
  /// persisted record in `configuration` (never a stale editor snapshot) and saving refuses to
  /// resurrect a service that was deleted in the meantime. Configuration is persisted before
  /// Keychain updates and rolled back if the Keychain write fails so both stores stay consistent.
  @discardableResult
  public func saveService(
    _ service: CloudTranslationService,
    isNew: Bool = false,
    credentialIntent: TranslationAPIKeyIntent = .keepExisting,
    selectAfterSave: Bool = false
  ) async -> Bool {
    await enqueueMutation {
      guard self.loadState == .ready else { return false }
      self.writeFailed = false
      let previous = self.configuration
      var next = previous
      var candidate = service
      if isNew {
        guard !previous.services.contains(where: { $0.id == service.id }) else {
          self.writeFailed = true
          return false
        }
        // New services always require explicit destination authorization after creation.
        candidate.authorizedDestination = nil
        guard candidate.isValidConfiguration else {
          self.writeFailed = true
          return false
        }
        next.services.append(candidate)
      } else {
        guard let index = previous.services.firstIndex(where: { $0.id == service.id }) else {
          self.writeFailed = true
          return false
        }
        // Inherit only the latest persisted authorization, never a stale editor snapshot.
        candidate.authorizedDestination = previous.services[index].authorizedDestination
        candidate = candidate.reconcilingAuthorization()
        guard candidate.isValidConfiguration else {
          self.writeFailed = true
          return false
        }
        next.services[index] = candidate
      }
      if selectAfterSave {
        next.selectBoth(.cloud(candidate.id))
      }

      enum KeyChange {
        case none
        case save(String)
        case remove
      }
      let keyChange: KeyChange
      switch credentialIntent {
      case .keepExisting:
        keyChange = .none
      case .remove:
        keyChange = .remove
      case .replace(let raw):
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        keyChange = trimmed.isEmpty ? .none : .save(trimmed)
      }

      do {
        try await self.configStore.save(next)
      } catch {
        self.writeFailed = true
        return false
      }

      do {
        switch keyChange {
        case .none:
          break
        case .save(let trimmed):
          try await self.keyStore.saveKey(trimmed, for: candidate.id)
        case .remove:
          try await self.keyStore.removeKey(for: candidate.id)
        }
      } catch {
        // Restore prior configuration on disk so config metadata and Keychain do not diverge.
        do {
          try await self.configStore.save(previous)
        } catch {
          var safeNext = next
          if let idx = safeNext.services.firstIndex(where: { $0.id == candidate.id }) {
            safeNext.services[idx].authorizedDestination = nil
          }
          self.configuration = safeNext
          self.loadState = .failed
        }
        await self.syncKeyPresence(for: candidate.id)
        self.writeFailed = true
        return false
      }

      self.configuration = next
      await self.syncKeyPresence(for: candidate.id)
      await self.refreshCacheCounts()
      return true
    }
  }

  /// Explicitly authorizes sending post text to `serviceID`'s exact current destination URL.
  @discardableResult
  public func authorizeService(
    _ serviceID: UUID, select: Bool = false, expectedDestination: String? = nil
  ) async -> Bool {
    await enqueueMutation {
      guard self.loadState == .ready,
        let index = self.configuration.services.firstIndex(where: { $0.id == serviceID }),
        let destination = self.configuration.services[index].normalizedDestination,
        expectedDestination == nil || destination == expectedDestination
      else { return false }
      var next = self.configuration
      next.services[index].authorizedDestination = destination
      if select {
        next.selectBoth(.cloud(serviceID))
      }
      return await self.persistSerialized(next)
    }
  }

  /// Revokes transmission authorization for `serviceID`.
  @discardableResult
  public func revokeAuthorization(_ serviceID: UUID) async -> Bool {
    await enqueueMutation {
      guard self.loadState == .ready,
        let index = self.configuration.services.firstIndex(where: { $0.id == serviceID })
      else { return false }
      var next = self.configuration
      next.services[index].authorizedDestination = nil
      return await self.persistSerialized(next)
    }
  }

  /// Deletes a cloud service, removes its Keychain API key, clears its cached translations, and
  /// switches selection back to built-in X if it was active.
  @discardableResult
  public func deleteService(_ serviceID: UUID) async -> Bool {
    await enqueueMutation {
      guard self.loadState == .ready,
        let existing = self.configuration.services.first(where: { $0.id == serviceID })
      else { return false }
      self.writeFailed = false
      let previous = self.configuration
      var next = previous
      next.services.removeAll { $0.id == serviceID }
      if next.articleSelection == .cloud(serviceID) {
        next.articleSelection = .apple
      }
      if next.automatic == .cloud(serviceID) { next.automatic = .strato }
      if next.manual == .cloud(serviceID) { next.manual = .x }
      if next.selection == .cloud(serviceID) {
        next.selection = .x
      }
      do {
        try await self.configStore.save(next)
      } catch {
        self.writeFailed = true
        return false
      }
      do {
        try await self.keyStore.removeKey(for: serviceID)
      } catch {
        do {
          try await self.configStore.save(previous)
        } catch {
          self.configuration = next
          self.loadState = .failed
        }
        await self.syncKeyPresence(for: serviceID)
        self.writeFailed = true
        return false
      }
      self.configuration = next
      self.configuredKeyIDs.remove(serviceID)
      await self.clearCacheForProvider?(existing.providerKey)
      await self.refreshCacheCounts()
      return true
    }
  }

  /// Runs an explicit configuration test against a fixed synthetic sample post.
  ///
  /// Never reads or sends a saved Keychain key when `credentialIntent == .remove`, when a new
  /// service has no saved key, or when the draft destination URL changed without explicit
  /// confirmation to reuse the stored key.
  public func testService(
    _ service: CloudTranslationService,
    credentialIntent: TranslationAPIKeyIntent,
    targetLanguage: String,
    confirmChangedDestinationKeyReuse: Bool = false
  ) async {
    guard service.isValidConfiguration else {
      testState = .failed(.endpointOrModel)
      return
    }
    let apiKeyForTest: String?
    switch credentialIntent {
    case .remove:
      testState = .failed(.missingAPIKey)
      return
    case .replace(let raw):
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        testState = .failed(.missingAPIKey)
        return
      }
      apiKeyForTest = trimmed
    case .keepExisting:
      guard let persisted = configuration.services.first(where: { $0.id == service.id }),
        hasKey(for: service.id)
      else {
        testState = .failed(.missingAPIKey)
        return
      }
      if persisted.normalizedDestination != service.normalizedDestination,
        !confirmChangedDestinationKeyReuse
      {
        testState = .failed(.unauthorized)
        return
      }
      apiKeyForTest = nil
    }
    testState = .testing
    let sample = TranslationPrompt.syntheticSampleText(forTarget: targetLanguage)
    let result = await tester.testConfiguration(
      service, apiKey: apiKeyForTest, targetLanguage: targetLanguage)
    switch result {
    case .success(let translation):
      testState = .succeeded(
        sample: sample,
        translated: translation.text,
        detectedSource: translation.detectedSource,
        providerName: translation.providerDisplayName ?? service.displayName)
    case .failure(let error):
      testState = .failed(error)
    }
  }

  public func resetTestState() {
    testState = .idle
  }

  public func clearCache(forProviderKey providerKey: String) async {
    guard !clearingCache else { return }
    clearingCache = true
    defer { clearingCache = false }
    await clearCacheForProvider?(providerKey)
    await refreshCacheCounts()
  }

  public func clearAllCache() async {
    guard !clearingCache else { return }
    clearingCache = true
    defer { clearingCache = false }
    await clearAllCacheHandler?()
    await refreshCacheCounts()
  }

  private func syncKeyPresence(for serviceID: UUID) async {
    if await keyStore.hasKey(for: serviceID) {
      configuredKeyIDs.insert(serviceID)
    } else {
      configuredKeyIDs.remove(serviceID)
    }
  }

  /// Serializes all configuration and Keychain mutations on `@MainActor` so overlapping calls
  /// rebuild from the latest committed `configuration` instead of clobbering earlier writes.
  private func enqueueMutation<T: Sendable>(
    _ operation: @escaping @MainActor () async -> T
  ) async -> T {
    pendingMutationCount += 1
    saving = true
    let previous = mutationTail
    let task = Task<T, Never> { @MainActor in
      await previous?.value
      return await operation()
    }
    mutationTail = Task { @MainActor in
      _ = await task.value
    }
    defer {
      pendingMutationCount -= 1
      saving = pendingMutationCount > 0
      if pendingMutationCount == 0 {
        mutationTail = nil
      }
    }
    return await task.value
  }

  private func persistSerialized(_ next: TranslationServiceConfiguration) async -> Bool {
    writeFailed = false
    do {
      try await configStore.save(next)
      configuration = next
      return true
    } catch {
      writeFailed = true
      return false
    }
  }
}
