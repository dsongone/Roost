import Foundation
public import RoostIdentity
import Synchronization

/// Only translators with a reusable cache can warm it for offscreen rows.
package protocol PostTranslationPrefetching: PostTranslating {
  func prefetch(_ request: PostTranslationRequest) async
  func savedTranslation(for request: PostTranslationRequest) async -> Translation?
}

/// Bounded, session-owned and optionally persistent translation reuse across previews, details,
/// and quotes. Coalesces duplicate concurrent reads, supports cache-bypassing retry/retranslate,
/// and prevents stale in-flight responses from overwriting newer retries or cleared caches.
public actor SharedPostTranslator: PostTranslationPrefetching {
  private struct InFlightEntry {
    let generation: UInt64
    let task: Task<Translation, any Error>
    var readers = 0
  }

  private struct ActiveWrite {
    let providerKey: String
    let task: Task<Void, Never>
  }

  /// The most recent translations, least recently used first. Behind a lock rather than the
  /// actor so a row can draw one in its first frame (`cachedTranslation(for:)`).
  private struct Memory {
    var values: [TranslationCacheKey: Translation] = [:]
    var order: [TranslationCacheKey] = []
    var retiredGenerations: [AccountID: UInt64] = [:]

    mutating func remove(where predicate: (TranslationCacheKey) -> Bool) {
      for key in order where predicate(key) { values.removeValue(forKey: key) }
      order.removeAll(where: predicate)
    }
  }

  private let source: any PostTranslating
  private let persistentCache: (any TranslationCaching)?
  private let credentialAuthority: CredentialRevisionAuthority?
  private nonisolated let memory = Mutex(Memory())
  private var inFlight: [TranslationCacheKey: InFlightEntry] = [:]
  private var activeWrites: [AccountID: [UUID: ActiveWrite]] = [:]
  private var providerClearEpochs: [String: UInt64] = [:]
  private var accountClearEpochs: [AccountID: UInt64] = [:]
  private var accountGenerations: [AccountID: UInt64] = [:]
  private var seenGenerations: [AccountID: UInt64] = [:]
  private var observedRemovalEpochs: [AccountID: UInt64] = [:]
  private var globalClearEpoch: UInt64 = 0
  private var nextGeneration: UInt64 = 0
  private var foregroundReads = 0
  private var prefetchReads = 0
  private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]

  public init(
    source: any PostTranslating,
    persistentCache: (any TranslationCaching)? = nil,
    credentialAuthority: CredentialRevisionAuthority? = nil
  ) {
    self.source = source
    self.persistentCache = persistentCache
    self.credentialAuthority = credentialAuthority
  }

  public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    try await translate(request, forceRefresh: false)
  }

  public func translate(
    _ request: PostTranslationRequest, forceRefresh: Bool
  ) async throws(PostTranslationError) -> Translation {
    foregroundReads += 1
    defer {
      foregroundReads -= 1
      resumePrefetches()
    }
    return try await read(request, forceRefresh: forceRefresh)
  }

  /// Visible calls never queue behind speculative reads. Keep the slot until the shared
  /// request finishes, even if its original page disappears and a visible row takes over.
  package func prefetch(_ request: PostTranslationRequest) async {
    let key = TranslationCacheKey(request)
    let account = key.owner.id
    invalidateRemovedStateIfNeeded(for: account)
    guard isOwnerCurrent(key.owner) else { return }
    let global = globalClearEpoch
    let provider = providerClearEpochs[request.providerKey] ?? 0
    let accountEpoch = accountClearEpochs[account] ?? 0
    while foregroundReads > 0 || prefetchReads >= 2 {
      guard !Task.isCancelled else { return }
      let id = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { waiting[id] = $0 }
      } onCancel: {
        Task { await self.cancelWait(id) }
      }
    }
    invalidateRemovedStateIfNeeded(for: account)
    guard !Task.isCancelled, global == globalClearEpoch,
      provider == (providerClearEpochs[request.providerKey] ?? 0),
      accountEpoch == (accountClearEpochs[account] ?? 0),
      isOwnerCurrent(key.owner),
      inFlight[key] == nil
    else { return }
    prefetchReads += 1
    defer {
      prefetchReads -= 1
      resumePrefetches()
    }
    var speculative = request
    speculative.priority = .prefetch
    _ = try? await read(speculative, forceRefresh: false)
  }

  private func cancelWait(_ id: UUID) {
    waiting.removeValue(forKey: id)?.resume()
  }

  private func resumePrefetches() {
    guard foregroundReads == 0, prefetchReads < 2, !waiting.isEmpty else { return }
    let pending = waiting.values
    waiting.removeAll()
    for waiter in pending { waiter.resume() }
  }

  /// History may inspect local results, but cannot start or join a provider request.
  package func savedTranslation(for request: PostTranslationRequest) async -> Translation? {
    let key = TranslationCacheKey(request)
    let account = key.owner.id
    invalidateRemovedStateIfNeeded(for: account)
    guard isOwnerCurrent(key.owner) else { return nil }
    if let value = cachedTranslation(for: request) { return value }
    let global = globalClearEpoch
    let provider = providerClearEpochs[key.providerKey] ?? 0
    let accountEpoch = accountClearEpochs[account] ?? 0
    guard !Task.isCancelled, let disk = await persistentCache?.read(key) else { return nil }
    invalidateRemovedStateIfNeeded(for: account)
    guard !Task.isCancelled, global == globalClearEpoch,
      provider == (providerClearEpochs[key.providerKey] ?? 0),
      accountEpoch == (accountClearEpochs[account] ?? 0),
      isOwnerCurrent(key.owner),
      disk.applies(to: key.sourceRevision)
    else { return nil }
    return cachedTranslation(for: request) ?? disk
  }

  private func read(
    _ request: PostTranslationRequest, forceRefresh: Bool
  ) async throws(PostTranslationError) -> Translation {
    let key = TranslationCacheKey(request)
    let account = key.owner.id
    invalidateRemovedStateIfNeeded(for: account)
    guard isOwnerCurrent(key.owner) else { throw .failed }
    let globalBefore = globalClearEpoch
    let providerBefore = providerClearEpochs[request.providerKey] ?? 0
    let accountBefore = accountClearEpochs[account] ?? 0
    if (seenGenerations[account] ?? 0) < key.owner.sessionGeneration {
      seenGenerations[account] = key.owner.sessionGeneration
    }

    if !forceRefresh {
      if let existing = inFlight[key] {
        return try await awaitResult(
          existing, for: key, cancellable: request.isArticle || Translation.isX(request.providerKey)
        )
      }
      if let saved = readMemory(key), saved.applies(to: request.textRevision) {
        return saved
      }
      if let persistentCache {
        let disk = await persistentCache.read(key)
        invalidateRemovedStateIfNeeded(for: account)
        guard !Task.isCancelled, globalClearEpoch == globalBefore,
          (providerClearEpochs[request.providerKey] ?? 0) == providerBefore,
          (accountClearEpochs[account] ?? 0) == accountBefore,
          isOwnerCurrent(key.owner)
        else { throw .failed }
        if let existing = inFlight[key] {
          return try await awaitResult(
            existing, for: key,
            cancellable: request.isArticle || Translation.isX(request.providerKey))
        }
        if let saved = readMemory(key), saved.applies(to: request.textRevision) {
          return saved
        }
        if let disk, disk.applies(to: request.textRevision) {
          storeMemory(disk, for: key)
          return disk
        }
      }
    } else {
      inFlight[key]?.task.cancel()
    }

    nextGeneration &+= 1
    let generation = nextGeneration
    let source = self.source
    let task = Task<Translation, any Error> {
      try Task.checkCancellation()
      let result = try await source.translate(request, forceRefresh: forceRefresh)
      guard result.applies(to: request.textRevision) else { throw PostTranslationError.failed }
      return result
    }
    let entry = InFlightEntry(generation: generation, task: task)
    inFlight[key] = entry

    defer {
      if inFlight[key]?.generation == generation {
        inFlight.removeValue(forKey: key)
      }
    }
    let result = try await awaitResult(
      entry, for: key, cancellable: request.isArticle || Translation.isX(request.providerKey))
    invalidateRemovedStateIfNeeded(for: account)
    guard inFlight[key]?.generation == generation,
      globalClearEpoch == globalBefore,
      (providerClearEpochs[request.providerKey] ?? 0) == providerBefore,
      (accountClearEpochs[account] ?? 0) == accountBefore,
      isOwnerCurrent(key.owner)
    else { throw .failed }
    storeMemory(result, for: key)
    if let persistentCache {
      let writeID = UUID()
      let writeTask = Task {
        await persistentCache.write(result, for: key)
      }
      activeWrites[account, default: [:]][writeID] = ActiveWrite(
        providerKey: request.providerKey, task: writeTask)
      defer {
        activeWrites[account]?.removeValue(forKey: writeID)
        if activeWrites[account]?.isEmpty == true {
          activeWrites.removeValue(forKey: account)
        }
      }
      await writeTask.value
    }
    invalidateRemovedStateIfNeeded(for: account)
    guard inFlight[key]?.generation == generation,
      globalClearEpoch == globalBefore,
      (providerClearEpochs[request.providerKey] ?? 0) == providerBefore,
      (accountClearEpochs[account] ?? 0) == accountBefore,
      isOwnerCurrent(key.owner)
    else { throw .failed }
    return result
  }

  /// Clears cached entries for a single provider (e.g. `"x"` or `"cloud:<uuid>"`), preventing
  /// already in-flight requests for that provider from repopulating the cleared cache.
  public func clearCache(forProviderKey providerKey: String) async {
    providerClearEpochs[providerKey, default: 0] &+= 1
    memory.withLock { $0.remove { $0.providerKey == providerKey } }
    for (key, entry) in inFlight where key.providerKey == providerKey {
      entry.task.cancel()
      inFlight.removeValue(forKey: key)
    }
    await drainWrites(forProviderKey: providerKey)
    await persistentCache?.clear(providerKey: providerKey)
  }

  /// Clears all cached translations across every provider.
  public func clearAllCache() async {
    globalClearEpoch &+= 1
    memory.withLock {
      $0.values.removeAll()
      $0.order.removeAll()
    }
    for entry in inFlight.values {
      entry.task.cancel()
    }
    inFlight.removeAll()
    await drainWrites()
    await persistentCache?.clearAll()
  }

  /// Advances the active session generation for `account`, retiring and purging older
  /// generations' in-memory entries and in-flight work without touching newer generations.
  public func synchronizeAccount(_ account: AccountRef) {
    invalidateRemovedStateIfNeeded(for: account.id)
    guard isOwnerCurrent(account) else { return }
    if let previous = accountGenerations[account.id], previous < account.sessionGeneration {
      accountClearEpochs[account.id, default: 0] &+= 1
      memory.withLock { memory in
        memory.retiredGenerations[account.id] = max(
          memory.retiredGenerations[account.id] ?? 0, previous)
        memory.remove {
          $0.owner.id == account.id && $0.owner.sessionGeneration <= previous
        }
      }
      for (key, entry) in inFlight
      where key.owner.id == account.id && key.owner.sessionGeneration <= previous {
        entry.task.cancel()
        inFlight.removeValue(forKey: key)
      }
    }
    accountGenerations[account.id] = max(
      accountGenerations[account.id] ?? 0, account.sessionGeneration)
    seenGenerations[account.id] = max(
      seenGenerations[account.id] ?? 0, account.sessionGeneration)
  }

  /// Stops in-flight translations, purges cached entries, drains pending disk writes, and
  /// removes persisted translations belonging to a removed account without disturbing other
  /// accounts' concurrent reads.
  public func removeAccount(_ account: AccountID) async {
    purgeAccount(account)
    await drainWrites(for: account)
    await persistentCache?.removeAccount(account)
  }

  /// Removes cached and in-flight translations for `account` unless `account` already has a live
  /// session in `credentialAuthority` (e.g. a late removal notification delivered after re-login).
  public func removeAccountIfNotActive(_ account: AccountID) async {
    if let credentialAuthority, credentialAuthority.hasActiveAccount(account) {
      invalidateRemovedStateIfNeeded(for: account)
      return
    }
    await removeAccount(account)
  }

  /// Stops in-flight translations, purges in-memory entries, and drains pending disk writes for
  /// every account not in `accounts` without disturbing retained accounts.
  public func retainAccounts(_ accounts: Set<AccountID>) async {
    var doomed = Set(accountGenerations.keys).subtracting(accounts)
    doomed.formUnion(Set(seenGenerations.keys).subtracting(accounts))
    doomed.formUnion(inFlight.keys.map(\.owner.id).filter { !accounts.contains($0) })
    doomed.formUnion(activeWrites.keys.filter { !accounts.contains($0) })
    let memoryDoomed: Set<AccountID> = memory.withLock { memory in
      Set(memory.order.map(\.owner.id).filter { !accounts.contains($0) })
    }
    doomed.formUnion(memoryDoomed)
    for account in doomed {
      purgeAccount(account)
    }
    for account in doomed {
      await drainWrites(for: account)
    }
  }

  public func cachedEntryCount(providerKey: String? = nil) async -> Int {
    if let persistentCache {
      return await persistentCache.entryCount(providerKey: providerKey)
    }
    return memory.withLock { memory in
      guard let providerKey else { return memory.values.count }
      return memory.values.keys.filter { $0.providerKey == providerKey }.count
    }
  }

  public nonisolated func cachedTranslation(for request: PostTranslationRequest) -> Translation? {
    if let credentialAuthority, !credentialAuthority.isSessionCurrent(account: request.owner) {
      return nil
    }
    return memory.withLock { memory -> Translation? in
      if let retired = memory.retiredGenerations[request.owner.id],
        request.owner.sessionGeneration <= retired
      {
        return nil
      }
      return memory.values[TranslationCacheKey(request)]
    }
    .flatMap { $0.applies(to: request.textRevision) ? $0 : nil }
  }

  private func isOwnerCurrent(_ owner: AccountRef) -> Bool {
    let retired = memory.withLock { $0.retiredGenerations[owner.id] }
    if let retired, owner.sessionGeneration <= retired { return false }
    if let credentialAuthority, !credentialAuthority.isSessionCurrent(account: owner) {
      return false
    }
    if let known = accountGenerations[owner.id], owner.sessionGeneration < known {
      return false
    }
    return true
  }

  private func invalidateRemovedStateIfNeeded(for account: AccountID) {
    guard let credentialAuthority else { return }
    let currentEpoch = credentialAuthority.removalEpoch(for: account)
    guard currentEpoch > (observedRemovalEpochs[account] ?? 0) else { return }
    observedRemovalEpochs[account] = currentEpoch
    var maxRetired = memory.withLock { memory -> UInt64 in
      var highest = memory.retiredGenerations[account] ?? 0
      for key in memory.order
      where key.owner.id == account && !credentialAuthority.isSessionCurrent(account: key.owner) {
        highest = max(highest, key.owner.sessionGeneration)
      }
      memory.remove {
        $0.owner.id == account && !credentialAuthority.isSessionCurrent(account: $0.owner)
      }
      if highest > 0 { memory.retiredGenerations[account] = highest }
      return highest
    }
    for (key, entry) in inFlight
    where key.owner.id == account && !credentialAuthority.isSessionCurrent(account: key.owner) {
      maxRetired = max(maxRetired, key.owner.sessionGeneration)
      entry.task.cancel()
      inFlight.removeValue(forKey: key)
    }
    if let tracked = accountGenerations[account],
      !credentialAuthority.isSessionCurrent(
        account: AccountRef(id: account, sessionGeneration: tracked))
    {
      maxRetired = max(maxRetired, tracked)
      accountGenerations.removeValue(forKey: account)
    }
    if let seen = seenGenerations[account],
      !credentialAuthority.isSessionCurrent(
        account: AccountRef(id: account, sessionGeneration: seen))
    {
      maxRetired = max(maxRetired, seen)
      seenGenerations.removeValue(forKey: account)
    }
    if maxRetired > 0 {
      memory.withLock {
        $0.retiredGenerations[account] = max($0.retiredGenerations[account] ?? 0, maxRetired)
      }
    }
    if !credentialAuthority.hasActiveAccount(account) {
      accountClearEpochs[account, default: 0] &+= 1
    }
  }

  private func purgeAccount(_ account: AccountID) {
    accountClearEpochs[account, default: 0] &+= 1
    if let credentialAuthority {
      observedRemovalEpochs[account] = max(
        observedRemovalEpochs[account] ?? 0, credentialAuthority.removalEpoch(for: account))
    }
    var maxRetired: UInt64 = 0
    if let current = accountGenerations.removeValue(forKey: account) {
      maxRetired = max(maxRetired, current)
    }
    if let seen = seenGenerations.removeValue(forKey: account) {
      maxRetired = max(maxRetired, seen)
    }
    for (key, entry) in inFlight where key.owner.id == account {
      maxRetired = max(maxRetired, key.owner.sessionGeneration)
      entry.task.cancel()
      inFlight.removeValue(forKey: key)
    }
    memory.withLock { memory in
      var highest = max(memory.retiredGenerations[account] ?? 0, maxRetired)
      for key in memory.order where key.owner.id == account {
        highest = max(highest, key.owner.sessionGeneration)
      }
      memory.remove { $0.owner.id == account }
      if highest > 0 {
        memory.retiredGenerations[account] = highest
      }
    }
  }

  private func drainWrites(for account: AccountID? = nil, forProviderKey providerKey: String? = nil)
    async
  {
    let tasks: [Task<Void, Never>]
    if let account {
      tasks = activeWrites[account].map { $0.values.map(\.task) } ?? []
    } else if let providerKey {
      tasks = activeWrites.values.flatMap(\.values)
        .filter { $0.providerKey == providerKey }
        .map(\.task)
    } else {
      tasks = activeWrites.values.flatMap(\.values).map(\.task)
    }
    for task in tasks {
      await task.value
    }
  }

  private func readMemory(_ key: TranslationCacheKey) -> Translation? {
    memory.withLock { memory in
      guard let value = memory.values[key] else { return nil }
      if let index = memory.order.firstIndex(of: key) {
        memory.order.remove(at: index)
        memory.order.append(key)
      }
      return value
    }
  }

  private func storeMemory(_ value: Translation, for key: TranslationCacheKey) {
    memory.withLock { memory in
      if let index = memory.order.firstIndex(of: key) {
        memory.order.remove(at: index)
      }
      memory.order.append(key)
      memory.values[key] = value
      while memory.order.count > 128 {
        memory.values.removeValue(forKey: memory.order.removeFirst())
      }
    }
  }

  // A long paragraph can issue several requests. Stop the remaining batches when the
  // last interested row leaves, but let a visible reader take over a prefetch.
  private func awaitResult(_ entry: InFlightEntry, for key: TranslationCacheKey, cancellable: Bool)
    async throws(PostTranslationError) -> Translation
  {
    if cancellable { inFlight[key]?.readers += 1 }
    do {
      let value = try await withTaskCancellationHandler {
        try await entry.task.value
      } onCancel: {
        if cancellable {
          Task { await self.releaseReader(key, generation: entry.generation) }
        }
      }
      guard !entry.task.isCancelled else { throw PostTranslationError.failed }
      return value
    } catch let error as PostTranslationError {
      throw error
    } catch {
      throw .failed
    }
  }

  private func releaseReader(_ key: TranslationCacheKey, generation: UInt64) {
    guard inFlight[key]?.generation == generation else { return }
    inFlight[key]?.readers -= 1
    if inFlight[key]?.readers == 0 {
      inFlight.removeValue(forKey: key)?.task.cancel()
    }
  }
}
