import Foundation
internal import GRDB
import RoostDiagnostics
import RoostIdentity
import RoostMedia
import Synchronization

/// Serial actor coordinating SQLite-backed media cache metadata (`media_blob` / `media_entry`)
/// and coalesced LRU access touches while keeping APFS blob file I/O outside SQLite transactions.
actor MediaIndexActor {
  private static let registry = Mutex<[String: MediaIndexActor]>([:])
  static func shared(root: URL) -> MediaIndexActor {
    let key = root.standardizedFileURL.path
    return registry.withLock { map in
      if let existing = map[key] { return existing }
      let created = MediaIndexActor()
      map[key] = created
      return created
    }
  }

  private struct GateState: Sendable {
    var retiredGenerations: [AccountID: UInt64] = [:]
    var generationFloors: [AccountID: UInt64] = [:]
  }

  private var generations: [AccountID: UInt64] = [:]
  private var pendingTouches: [String: (namespace: String, order: Int64)] = [:]
  private var localSequence: Int64?
  private var touchFlushTask: Task<Void, Never>?
  private var activeRetiredDirectories: Set<String> = []

  func synchronizeMedia(_ owner: AccountRef) {
    applyPendingGenerationFloor(for: owner.id)
    if owner.sessionGeneration > (generations[owner.id] ?? 0) {
      generations[owner.id] = owner.sessionGeneration
    }
  }

  private nonisolated let gate = Mutex(GateState())

  nonisolated func prepareRemoval(_ account: AccountID, generation: UInt64) {
    gate.withLock { state in
      state.retiredGenerations[account] = max(generation, state.retiredGenerations[account] ?? 0)
      state.generationFloors.removeValue(forKey: account)
    }
  }

  nonisolated func noteInstalled(_ account: AccountID, generation: UInt64) {
    gate.withLock { state in
      state.retiredGenerations.removeValue(forKey: account)
      state.generationFloors[account] = generation
    }
  }

  nonisolated func clearRemovalFence(_ account: AccountID) {
    gate.withLock { state in
      state.retiredGenerations.removeValue(forKey: account)
      state.generationFloors[account] = 0
    }
  }

  /// Revokes admission immediately (nonisolated) and awaits the actor executor so any already
  /// admitted in-flight `storeMedia` write finishes and cleans up before account rows and disk
  /// directories are removed.
  nonisolated func beginRemovalAndDrain(_ account: AccountID, generation: UInt64) async {
    prepareRemoval(account, generation: generation)
    await finishDrainingRemoval(account)
  }

  private func finishDrainingRemoval(_ account: AccountID) {
    generations.removeValue(forKey: account)
    let namespace = PersistenceActor.mediaNamespace(account)
    pendingTouches = pendingTouches.filter { $0.value.namespace != namespace }
  }

  func removeAccountDirectoryOnDisk(account: AccountID, cacheRoot: URL) async throws {
    let namespace = PersistenceActor.mediaNamespace(account)
    pendingTouches = pendingTouches.filter { $0.value.namespace != namespace }
    let files = MediaCacheFiles(root: cacheRoot)
    let candidates = try files.removalCandidates { $0 == namespace }
    let retired = try files.stageRemoval(candidates)
    _ = try await removeRetired(retired, files: files)
  }

  private func applyPendingGenerationFloor(for account: AccountID) {
    if let floor = gate.withLock({ $0.generationFloors.removeValue(forKey: account) }) {
      generations[account] = floor
    }
  }

  nonisolated func isRetired(_ owner: AccountRef) -> Bool {
    guard let retired = gate.withLock({ $0.retiredGenerations[owner.id] }) else { return false }
    return owner.sessionGeneration <= retired
  }

  private func checkNotRetired(_ owner: AccountRef?) throws {
    if let owner, isRetired(owner) {
      throw MediaCacheError.superseded
    }
  }

  private func validate(_ scope: MediaCacheScope, owner: AccountRef?) throws {
    try Task.checkCancellation()
    switch scope {
    case .publicResource:
      guard owner == nil else { throw MediaCacheError.wrongOwner }
    case .account(let id):
      guard let owner, owner.id == id else { throw MediaCacheError.wrongOwner }
      try checkNotRetired(owner)
      applyPendingGenerationFloor(for: id)
      guard owner.sessionGeneration >= (generations[id] ?? 0) else {
        throw MediaCacheError.superseded
      }
      synchronizeMedia(owner)
    }
  }

  private func checkFence(_ conn: Database, owner: AccountRef?) throws {
    guard let owner else { return }
    if try RoostCacheDatabase.isFenced(
      conn, accountKey: owner.id.storageKey, generation: owner.sessionGeneration)
    {
      throw MediaCacheError.superseded
    }
  }

  private func nextOrder(_ conn: Database) throws -> Int64 {
    let current: Int64
    if let cached = localSequence {
      current = cached
    } else {
      let stored = try Int64.fetchOne(
        conn, sql: "SELECT int_value FROM cache_meta WHERE key = 'media_access_seq'")
      if let stored {
        current = stored
      } else {
        current =
          try Int64.fetchOne(conn, sql: "SELECT COALESCE(MAX(access_order), 0) FROM media_entry")
          ?? 0
      }
    }
    guard current >= 0, current < Int64.max else { throw MediaCacheError.sequenceExhausted }
    let next = current + 1
    localSequence = next
    return next
  }

  private func persistSequence(_ conn: Database) throws {
    guard let seq = localSequence else { return }
    try conn.execute(
      sql: """
        INSERT INTO cache_meta (key, int_value) VALUES ('media_access_seq', ?)
        ON CONFLICT(key) DO UPDATE SET int_value = MAX(cache_meta.int_value, excluded.int_value)
        """,
      arguments: [seq])
  }

  private func applyPendingTouches(_ conn: Database) throws {
    guard !pendingTouches.isEmpty else { return }
    let batch = pendingTouches
    pendingTouches.removeAll()
    for (keyDigest, entry) in batch {
      try conn.execute(
        sql: "UPDATE media_entry SET access_order = MAX(access_order, ?) WHERE key_digest = ?",
        arguments: [entry.order, keyDigest])
    }
    try persistSequence(conn)
  }

  private func clearTouchTimer() {
    touchFlushTask?.cancel()
    touchFlushTask = nil
  }

  func flushMediaAccesses(cacheRoot: URL) throws {
    clearTouchTimer()
    guard !pendingTouches.isEmpty else { return }
    guard let db = try RoostCacheDatabase.existing(root: cacheRoot) else {
      pendingTouches.removeAll()
      return
    }
    do {
      try db.write { conn in
        try applyPendingTouches(conn)
      }
    } catch {
      Diagnostics(category: .persistence).record(.mediaCacheAccessFlushFailed)
      throw error
    }
  }

  private func recordTouch(
    keyDigest: String, namespace: String, db: RoostCacheDatabase, cacheRoot: URL
  ) throws {
    let order: Int64
    if let current = localSequence {
      guard current < Int64.max else { throw MediaCacheError.sequenceExhausted }
      order = current + 1
      localSequence = order
    } else {
      order = try db.read { conn in
        try Int64.fetchOne(
          conn, sql: "SELECT int_value FROM cache_meta WHERE key = 'media_access_seq'")
          ?? (try Int64.fetchOne(
            conn, sql: "SELECT COALESCE(MAX(access_order), 0) FROM media_entry") ?? 0)
      }
      guard order >= 0, order < Int64.max else { throw MediaCacheError.sequenceExhausted }
      localSequence = order + 1
    }
    pendingTouches[keyDigest] = (namespace: namespace, order: localSequence ?? order)
    if pendingTouches.count >= 256 {
      try flushMediaAccesses(cacheRoot: cacheRoot)
    } else if touchFlushTask == nil {
      touchFlushTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(30))
        try? await self?.flushMediaAccesses(cacheRoot: cacheRoot)
      }
    }
  }

  func loadMedia(
    _ key: MediaByteKey, owner: AccountRef?, configuration: MediaCacheConfiguration, now: Date
  ) throws -> MediaCachedBytes? {
    try validate(key.scope, owner: owner)
    guard let db = try RoostCacheDatabase.existing(root: configuration.cacheRoot) else {
      return nil
    }
    let keyDigest = key.digest
    let namespaceDigest = key.namespaceDigest
    let row: (hash: String, byteCount: Int64, expiresAt: Double)? = try db.read { conn in
      try checkFence(conn, owner: owner)
      guard
        let found = try Row.fetchOne(
          conn,
          sql: """
            SELECT namespace, content_hash, byte_count, expires_at
            FROM media_entry WHERE key_digest = ?
            """,
          arguments: [keyDigest])
      else { return nil }
      let ns: String = found["namespace"]
      guard ns == namespaceDigest else { return nil }
      return (found["content_hash"], found["byte_count"], found["expires_at"])
    }
    guard let row, MediaCacheFiles.validDigest(namespaceDigest),
      MediaCacheFiles.validDigest(row.hash),
      row.byteCount >= 0, row.byteCount <= Int64(configuration.policy.maximumEntryBytes)
    else { return nil }
    let data: Data
    do {
      guard
        let bytes = try configuration.files.read(
          namespace: namespaceDigest, blob: row.hash, expectedBytes: Int(row.byteCount))
      else { return nil }
      data = bytes
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      Diagnostics(category: .persistence).record(
        .mediaCacheReadFailed, cause: classifyPersistenceFailure(error), stage: .cacheRead)
      return nil
    }
    try recordTouch(
      keyDigest: keyDigest, namespace: namespaceDigest, db: db, cacheRoot: configuration.cacheRoot)
    _ = now
    return MediaCachedBytes(data: data, expiresAt: Date(timeIntervalSince1970: row.expiresAt))
  }

  private func validatedExpiration(
    data: Data, policy: MediaCachePolicy, now: Date, maxAge: TimeInterval?
  ) throws -> Date {
    guard !data.isEmpty else { throw MediaCacheError.invalidData }
    guard data.count <= policy.maximumEntryBytes, data.count <= policy.byteCapacity else {
      throw MediaCacheError.oversized
    }
    guard now.timeIntervalSince1970.isFinite,
      maxAge.map({ $0.isFinite && $0 >= 0 }) ?? true
    else { throw MediaCacheError.invalidPolicy }
    return now.addingTimeInterval(min(maxAge ?? policy.readFreshness, policy.readFreshness))
  }

  private static func decrementBlob(
    _ conn: Database, namespace: String, hash: String
  ) throws -> MediaBlobIdentity? {
    try conn.execute(
      sql: """
        UPDATE media_blob SET ref_count = ref_count - 1
        WHERE namespace = ? AND content_hash = ?
        """,
      arguments: [namespace, hash])
    let remaining: Int =
      try Int.fetchOne(
        conn,
        sql: "SELECT ref_count FROM media_blob WHERE namespace = ? AND content_hash = ?",
        arguments: [namespace, hash]) ?? 0
    if remaining <= 0 {
      try conn.execute(
        sql: "DELETE FROM media_blob WHERE namespace = ? AND content_hash = ?",
        arguments: [namespace, hash])
      return MediaBlobIdentity(namespace: namespace, hash: hash)
    }
    return nil
  }

  func storeMedia(
    _ data: Data, key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?,
    configuration: MediaCacheConfiguration, now: Date
  ) throws -> MediaCachedBytes {
    try Diagnostics(category: .persistence).measure(
      .mediaCacheStore, failure: .mediaCacheStoreFailed, stage: .mediaStore,
      classify: classifyPersistenceFailure
    ) {
      try validate(key.scope, owner: owner)
      if let owner, let existingDB = try RoostCacheDatabase.existing(root: configuration.cacheRoot)
      {
        try existingDB.read { conn in
          try checkFence(conn, owner: owner)
        }
      }
      let policy = configuration.policy
      let expires = try validatedExpiration(data: data, policy: policy, now: now, maxAge: maxAge)
      let keyDigest = key.digest
      let namespaceDigest = key.namespaceDigest
      let contentHash = MediaCacheFiles.digest(data)
      let byteCount = Int64(data.count)
      let wroteNewBlob = try configuration.files.write(
        data, namespace: namespaceDigest, blob: contentHash)
      let db: RoostCacheDatabase
      let unreferenced: [MediaBlobIdentity]
      do {
        try checkNotRetired(owner)
        db = try RoostCacheDatabase.shared(root: configuration.cacheRoot)
        unreferenced = try db.write { conn in
          try checkNotRetired(owner)
          try checkFence(conn, owner: owner)
          try applyPendingTouches(conn)
          let order = try nextOrder(conn)
          var dropped: [MediaBlobIdentity] = []
          if let existing = try Row.fetchOne(
            conn,
            sql: "SELECT namespace, content_hash FROM media_entry WHERE key_digest = ?",
            arguments: [keyDigest])
          {
            if let gone = try Self.decrementBlob(
              conn, namespace: existing["namespace"], hash: existing["content_hash"])
            {
              dropped.append(gone)
            }
          }
          if let existingBlobBytes = try Int64.fetchOne(
            conn,
            sql: "SELECT byte_count FROM media_blob WHERE namespace = ? AND content_hash = ?",
            arguments: [namespaceDigest, contentHash])
          {
            guard existingBlobBytes == byteCount else { throw MediaCacheError.corruptIndex }
            try conn.execute(
              sql: """
                UPDATE media_blob SET ref_count = ref_count + 1
                WHERE namespace = ? AND content_hash = ?
                """,
              arguments: [namespaceDigest, contentHash])
          } else {
            try conn.execute(
              sql: """
                INSERT INTO media_blob (namespace, content_hash, byte_count, ref_count)
                VALUES (?, ?, ?, 1)
                """,
              arguments: [namespaceDigest, contentHash, byteCount])
          }
          try conn.execute(
            sql: """
              INSERT INTO media_entry (
                key_digest, namespace, content_hash, byte_count, stored_at, expires_at, access_order
              ) VALUES (?, ?, ?, ?, ?, ?, ?)
              ON CONFLICT(key_digest) DO UPDATE SET
                namespace = excluded.namespace,
                content_hash = excluded.content_hash,
                byte_count = excluded.byte_count,
                stored_at = excluded.stored_at,
                expires_at = excluded.expires_at,
                access_order = excluded.access_order
              """,
            arguments: [
              keyDigest, namespaceDigest, contentHash, byteCount,
              now.timeIntervalSince1970, expires.timeIntervalSince1970, order,
            ])
          dropped.append(
            contentsOf: try Self.evictOverBudget(
              conn, capacity: Int64(policy.byteCapacity), maxEntries: policy.maximumEntries,
              protectedKey: keyDigest))
          try persistSequence(conn)
          return dropped
        }
      } catch MediaCacheError.superseded {
        if wroteNewBlob {
          try? configuration.files.remove(namespace: namespaceDigest, blob: contentHash)
          configuration.files.removeNamespaceDirectoryIfEmpty(namespaceDigest)
        }
        throw MediaCacheError.superseded
      }
      let stillReferenced = try referencedBlobs(db: db)
      let toDelete = Set(unreferenced).filter { !stillReferenced.contains($0) }
      if !toDelete.isEmpty {
        try configuration.files.remove(toDelete)
      }
      return MediaCachedBytes(data: data, expiresAt: expires)
    }
  }

  private static func evictOverBudget(
    _ conn: Database, capacity: Int64, maxEntries: Int, protectedKey: String?
  ) throws -> [MediaBlobIdentity] {
    var dropped: [MediaBlobIdentity] = []
    var totalBytes =
      try Int64.fetchOne(conn, sql: "SELECT COALESCE(SUM(byte_count), 0) FROM media_blob") ?? 0
    var totalCount = try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM media_entry") ?? 0
    while totalBytes > capacity || totalCount > maxEntries {
      let victims: [Row]
      if let protectedKey {
        victims = try Row.fetchAll(
          conn,
          sql: """
            SELECT key_digest, namespace, content_hash, byte_count FROM media_entry
            WHERE key_digest != ?
            ORDER BY access_order ASC, key_digest ASC
            LIMIT 64
            """,
          arguments: [protectedKey])
      } else {
        victims = try Row.fetchAll(
          conn,
          sql: """
            SELECT key_digest, namespace, content_hash, byte_count FROM media_entry
            ORDER BY access_order ASC, key_digest ASC
            LIMIT 64
            """)
      }
      if victims.isEmpty { break }
      for victim in victims {
        guard totalBytes > capacity || totalCount > maxEntries else { break }
        let key: String = victim["key_digest"]
        let ns: String = victim["namespace"]
        let hash: String = victim["content_hash"]
        let bytes: Int64 = victim["byte_count"]
        try conn.execute(sql: "DELETE FROM media_entry WHERE key_digest = ?", arguments: [key])
        totalCount -= 1
        if let gone = try decrementBlob(conn, namespace: ns, hash: hash) {
          dropped.append(gone)
          totalBytes -= bytes
        }
      }
    }
    return dropped
  }

  func removeMedia(_ key: MediaByteKey, owner: AccountRef?, configuration: MediaCacheConfiguration)
    throws
  {
    try validate(key.scope, owner: owner)
    guard let db = try RoostCacheDatabase.existing(root: configuration.cacheRoot) else { return }
    let keyDigest = key.digest
    let namespaceDigest = key.namespaceDigest
    pendingTouches.removeValue(forKey: keyDigest)
    let gone: MediaBlobIdentity? = try db.write { conn in
      guard
        let row = try Row.fetchOne(
          conn,
          sql: "SELECT namespace, content_hash FROM media_entry WHERE key_digest = ?",
          arguments: [keyDigest]),
        (row["namespace"] as String) == namespaceDigest
      else { return nil }
      try conn.execute(sql: "DELETE FROM media_entry WHERE key_digest = ?", arguments: [keyDigest])
      return try Self.decrementBlob(conn, namespace: namespaceDigest, hash: row["content_hash"])
    }
    if let gone {
      try configuration.files.remove(namespace: gone.namespace, blob: gone.hash)
    }
  }

  func clearMedia(
    scope: MediaCacheScope, owner: AccountRef?, configuration: MediaCacheConfiguration
  ) async throws {
    try validate(scope, owner: owner)
    let namespace = MediaByteKey(scope: scope, resource: "", variant: "").namespaceDigest
    pendingTouches = pendingTouches.filter { $0.value.namespace != namespace }
    let candidates = try configuration.files.removalCandidates { $0 == namespace }
    if let db = try RoostCacheDatabase.existing(root: configuration.cacheRoot) {
      let deleted: Int = try db.write { conn in
        try conn.execute(sql: "DELETE FROM media_entry WHERE namespace = ?", arguments: [namespace])
        let count = conn.changesCount
        try conn.execute(sql: "DELETE FROM media_blob WHERE namespace = ?", arguments: [namespace])
        return count
      }
      if deleted > 0 {
        db.incrementalVacuum()
      }
    }
    let retired = try configuration.files.stageRemoval(candidates)
    _ = try await removeRetired(retired, files: configuration.files)
  }

  func retainMedia(_ accounts: Set<AccountID>, configuration: MediaCacheConfiguration) async throws
  {
    try Task.checkCancellation()
    let namespaces = Set(accounts.map(PersistenceActor.mediaNamespace)).union([
      PersistenceActor.publicMediaNamespace
    ])
    pendingTouches = pendingTouches.filter { namespaces.contains($0.value.namespace) }
    let candidates = try configuration.files.removalCandidates { !namespaces.contains($0) }
    if let db = try RoostCacheDatabase.existing(root: configuration.cacheRoot) {
      let deleted: Int = try db.write { conn in
        let existing = try String.fetchAll(
          conn,
          sql:
            "SELECT DISTINCT namespace FROM media_entry UNION SELECT DISTINCT namespace FROM media_blob"
        )
        var count = 0
        for ns in existing where !namespaces.contains(ns) {
          try conn.execute(sql: "DELETE FROM media_entry WHERE namespace = ?", arguments: [ns])
          count += conn.changesCount
          try conn.execute(sql: "DELETE FROM media_blob WHERE namespace = ?", arguments: [ns])
        }
        return count
      }
      if deleted > 0 {
        db.incrementalVacuum()
      }
    }
    let retired = try configuration.files.stageRemoval(candidates)
    _ = try await removeRetired(retired, files: configuration.files)
  }

  func cleanupMedia(configuration: MediaCacheConfiguration, now: Date, force: Bool) async throws
    -> MediaCacheCleanup
  {
    try Task.checkCancellation()
    guard now.timeIntervalSince1970.isFinite else { throw MediaCacheError.invalidPolicy }
    let policy = configuration.policy
    guard let db = try RoostCacheDatabase.existing(root: configuration.cacheRoot) else {
      let work = try await configuration.files.findSweepWork(
        references: [], now: now, grace: policy.orphanGrace)
      var orphans = try configuration.files.removeSweepCandidates(
        work.candidates, references: [], now: now, grace: policy.orphanGrace)
      orphans += try await removeRetired(work.retiredDirectories, files: configuration.files)
      return MediaCacheCleanup(removedEntries: 0, removedOrphans: orphans, skipped: false)
    }
    if !force {
      let lastCleanup: Double? = try db.read { conn in
        try Double.fetchOne(
          conn, sql: "SELECT date_value FROM cache_meta WHERE key = 'media_last_cleanup'")
      }
      if let lastCleanup {
        let last = Date(timeIntervalSince1970: lastCleanup)
        if now >= last && now.timeIntervalSince(last) < policy.cleanupInterval {
          return MediaCacheCleanup(removedEntries: 0, removedOrphans: 0, skipped: true)
        }
      }
    }
    let cutoff = now.timeIntervalSince1970 - policy.retention
    let outcome: (removed: Int, dropped: [MediaBlobIdentity]) = try db.write { conn in
      try applyPendingTouches(conn)
      var removed = 0
      var dropped: [MediaBlobIdentity] = []
      let expired = try Row.fetchAll(
        conn,
        sql: "SELECT key_digest, namespace, content_hash FROM media_entry WHERE stored_at < ?",
        arguments: [cutoff])
      for row in expired {
        let key: String = row["key_digest"]
        try conn.execute(sql: "DELETE FROM media_entry WHERE key_digest = ?", arguments: [key])
        removed += 1
        if let gone = try Self.decrementBlob(
          conn, namespace: row["namespace"], hash: row["content_hash"])
        {
          dropped.append(gone)
        }
      }
      let evicted = try Self.evictOverBudget(
        conn, capacity: Int64(policy.byteCapacity), maxEntries: policy.maximumEntries,
        protectedKey: nil)
      dropped.append(contentsOf: evicted)
      removed += evicted.count
      try conn.execute(
        sql: """
          INSERT INTO cache_meta (key, int_value, date_value) VALUES ('media_last_cleanup', 0, ?)
          ON CONFLICT(key) DO UPDATE SET date_value = excluded.date_value
          """,
        arguments: [now.timeIntervalSince1970])
      return (removed, dropped)
    }
    if !outcome.dropped.isEmpty {
      try configuration.files.remove(Set(outcome.dropped))
      db.incrementalVacuum()
    }
    let refs = try referencedBlobs(db: db)
    let work = try await configuration.files.findSweepWork(
      references: refs, now: now, grace: policy.orphanGrace)
    var orphans = 0
    if !work.candidates.isEmpty {
      let latestRefs = try referencedBlobs(db: db)
      orphans += try configuration.files.removeSweepCandidates(
        work.candidates, references: latestRefs, now: now, grace: policy.orphanGrace)
    }
    orphans += try await removeRetired(work.retiredDirectories, files: configuration.files)
    return MediaCacheCleanup(
      removedEntries: outcome.removed, removedOrphans: orphans, skipped: false)
  }

  private func referencedBlobs(db: RoostCacheDatabase) throws -> Set<MediaBlobIdentity> {
    try db.read { conn in
      let rows = try Row.fetchAll(conn, sql: "SELECT namespace, content_hash FROM media_blob")
      var set = Set<MediaBlobIdentity>(minimumCapacity: rows.count)
      for row in rows {
        set.insert(MediaBlobIdentity(namespace: row["namespace"], hash: row["content_hash"]))
      }
      return set
    }
  }

  private func removeRetired(_ names: [String], files: MediaCacheFiles) async throws -> Int {
    let claimed = names.filter { activeRetiredDirectories.insert($0).inserted }
    guard !claimed.isEmpty else { return 0 }
    defer { activeRetiredDirectories.subtract(claimed) }
    return try await files.removeRetiredDirectories(claimed)
  }
}
