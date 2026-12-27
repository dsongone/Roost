public import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostText

public nonisolated struct ThreadUncertainAcknowledgement: Sendable, Equatable {
  public let owner: AccountRef
  public let groupID: UUID
  public let groupRevision: UUID
  public let nextItemID: UUID
  public let nextItemRevision: UUID?
  public let attempt: UUID
}

@MainActor @Observable
public final class ThreadComposerModel {
  var sendDelay: SendDelayController
  public let owner: AccountRef
  public internal(set) var group: ThreadDraft {
    didSet {
      guard group != oldValue else { return }
      syncItemSlots(previousItems: oldValue.items)
      refreshDerivedState()
    }
  }
  public internal(set) var publication: ThreadPublishSnapshot? {
    didSet {
      guard publication != oldValue else { return }
      refreshDerivedState()
    }
  }
  public internal(set) var busy = false {
    didSet {
      guard busy != oldValue else { return }
      refreshDerivedState()
    }
  }
  public internal(set) var failed = false
  public internal(set) var conflict = false
  public internal(set) var deleted = false {
    didSet {
      guard deleted != oldValue else { return }
      refreshDerivedState()
    }
  }
  /// Observed as a whole; part views read one item via `text(for:)` and `remaining(for:)` so
  /// typing in one part never invalidates sibling parts or the enclosing editor.
  @ObservationIgnored private var storedTextEdits: [UUID: String] = [:]
  @ObservationIgnored private var storedEditBases: [UUID: PartEditBase] = [:]
  @ObservationIgnored private var externalEditConflict = false
  @ObservationIgnored private var deferredExternalSnapshot: ThreadPublishSnapshot?
  @ObservationIgnored var addingPartInFlight = false
  public private(set) var textEdits: [UUID: String] {
    get {
      access(keyPath: \.textEdits)
      return storedTextEdits
    }
    set {
      let old = storedTextEdits
      withMutation(keyPath: \.textEdits) { storedTextEdits = newValue }
      publishChangedEdits(from: old, to: newValue)
      refreshDerivedState()
    }
  }
  /// Flips only when unsaved text transitions between empty and non-empty.
  public private(set) var hasUnsavedText = false
  /// True while this thread came from continuing an unsaved post and has not been explicitly
  /// saved or started yet; closing asks whether to save or discard the whole thread.
  public internal(set) var hasUnsavedContinuation = false {
    didSet {
      guard hasUnsavedContinuation != oldValue else { return }
      refreshDerivedState()
    }
  }
  /// True when closing the editor should ask before saving or discarding unsaved work.
  public private(set) var needsCloseConfirmation = false
  /// Whether discarding on close deletes the entire local thread instead of reverting text edits.
  public var discardsWholeThreadOnClose: Bool { savedIsEmpty || hasUnsavedContinuation }
  /// The first unsent part with nothing in it, which keeps the thread from publishing.
  public private(set) var emptyPart: Int? = nil
  public private(set) var canPublish = false
  @ObservationIgnored private let textSlots = KeyedObservation<UUID, String>()
  @ObservationIgnored private let remainingSlots = KeyedObservation<UUID, Int>()
  @ObservationIgnored private var itemStates: [UUID: PartLengthState] = [:]
  @ObservationIgnored private var pendingLengthIDs: [UUID] = []
  @ObservationIgnored private var lengthTask: Task<Void, Never>?
  @ObservationIgnored private let measureRemaining: (String) -> Int
  @ObservationIgnored private let measureLongRemaining: (@Sendable (String) async -> Int)?

  // Text shares its buffer with the current draft or edit. Moving an item or
  // committing the same text keeps both its display and submission counts.
  private nonisolated struct PartInput: Equatable, Sendable {
    let text: String
    let videoSource: DraftVideoSource?

    @concurrent
    func counts(using measure: @Sendable (String) async -> Int) async -> (Int, Int) {
      let raw = await measure(text)
      guard !Task.isCancelled, let videoSource else { return (raw, raw) }
      let submitted = videoSource.compose(text)
      return (raw, submitted == text ? raw : await measure(submitted))
    }

    var needsBackgroundCount: Bool {
      ComposerTextCounting.requiresAsynchronousMeasurement(text, videoSource: videoSource)
    }
  }

  private struct PartLengthState {
    let input: PartInput
    var raw: Int?
    var submitted: Int?
  }

  private struct PartEditBase: Equatable {
    let text: String
    let attachments: [DraftAttachment]
    let options: DraftPostOptions
    let videoSource: DraftVideoSource?
    let target: DraftTarget

    init(_ item: Draft) {
      text = item.text
      attachments = item.attachments
      options = item.options
      videoSource = item.videoSource
      target = item.target
    }

    func matches(_ item: Draft) -> Bool {
      text == item.text
        && attachments == item.attachments
        && options == item.options
        && videoSource == item.videoSource
        && target == item.target
    }
  }

  private static func isBlankText(_ text: String) -> Bool {
    if let first = text.utf8.first, first > 0x20, first < 0x7F { return false }
    return !text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
  }

  private func currentText(for id: UUID) -> String {
    if let edit = storedTextEdits[id] { return edit }
    return group.items.first { $0.id == id }?.text ?? ""
  }

  public func text(for id: UUID) -> String {
    textSlots.value(for: id, current: currentText(for: id)) ?? ""
  }

  /// Only the edited part observes its pending and completed count.
  func displayRemaining(for id: UUID) -> Int? {
    remainingSlots.value(for: id, current: itemStates[id]?.raw)
  }

  public func remaining(for id: UUID) -> Int {
    displayRemaining(for: id) ?? measureRemaining(currentText(for: id))
  }

  subscript(partText id: UUID) -> String {
    get { text(for: id) }
    set { setText(newValue, for: id) }
  }

  private var canEditText: Bool {
    guard !isRunning, group.revision != nil, !deleted else { return false }
    guard !busy || addingPartInFlight else { return false }
    switch publication?.phase {
    case .uncertain?, .needsVerification?: return false
    default: return true
    }
  }

  public func setText(_ value: String, for id: UUID) {
    guard canEditText, let index = group.items.firstIndex(where: { $0.id == id }),
      index >= group.confirmed.count
    else { return }
    let item = group.items[index]
    let previous = currentText(for: id)
    if value == item.text {
      if storedTextEdits[id] != nil {
        withMutation(keyPath: \.textEdits) {
          _ = storedTextEdits.removeValue(forKey: id)
          _ = storedEditBases.removeValue(forKey: id)
        }
      }
    } else if storedTextEdits[id] != value {
      if storedEditBases[id] == nil {
        storedEditBases[id] = PartEditBase(item)
      }
      withMutation(keyPath: \.textEdits) { storedTextEdits[id] = value }
    }
    if value != previous {
      textSlots.publish(id, value)
      updateLength(for: id, text: value, videoSource: item.videoSource, prioritize: true)
      refreshDerivedState()
    }
  }
  /// Drops typed text that was not saved; saved parts and attachments stay.
  public func discardTextChanges() {
    guard !storedTextEdits.isEmpty || externalEditConflict else { return }
    let old = storedTextEdits
    withMutation(keyPath: \.textEdits) {
      storedTextEdits.removeAll()
      storedEditBases.removeAll()
    }
    externalEditConflict = false
    let deferred = deferredExternalSnapshot
    deferredExternalSnapshot = nil
    if let deferred {
      apply(deferred, allowOverwriteConflict: true)
      failed = false
      conflict = false
    } else {
      publishChangedEdits(from: old, to: storedTextEdits)
      refreshDerivedState()
    }
  }
  public func saveTextChanges() async -> Bool {
    guard !externalEditConflict else {
      failed = true
      conflict = true
      return false
    }
    guard !storedTextEdits.isEmpty else { return !failed }
    guard canEdit else { return false }
    do {
      _ = try await save(group)
      return true
    } catch { return false }
  }
  public var isEmpty: Bool { computeIsEmpty() }
  /// A new thread is saved blank as soon as it opens; discarding it removes the whole draft.
  public var savedIsEmpty: Bool { Self.isBlank(group) }
  private func computeIsEmpty() -> Bool {
    group.confirmed.isEmpty
      && group.items.allSatisfy { item in
        let text = storedTextEdits[item.id] ?? item.text
        return Self.isBlankText(text) && item.allAttachments.isEmpty && item.poll == nil
      }
  }
  private func computeEmptyPart() -> Int? {
    let items = group.items
    guard items.count >= 2, !computeIsEmpty() else { return nil }
    return items.indices.dropFirst(group.confirmed.count).first { index in
      let item = items[index]
      let text = storedTextEdits[item.id] ?? item.text
      return Self.isBlankText(text) && item.allAttachments.isEmpty && item.poll == nil
    }
  }
  private var composingParts: Set<UUID> = []
  func setComposing(_ composing: Bool, part: UUID) {
    if composing { composingParts.insert(part) } else { composingParts.remove(part) }
    refreshDerivedState()
  }
  private func computeCanPublish() -> Bool {
    guard !externalEditConflict else { return false }
    guard !group.items.contains(where: { composingParts.contains($0.id) }) else { return false }
    guard publishingAvailable, !busy, !isRunning, !group.isComplete, group.revision != nil
    else { return false }
    if case .uncertain? = publication?.phase { return false }
    if case .needsVerification? = publication?.phase { return true }
    guard (2...ThreadDraft.maximumItems).contains(group.items.count) else { return false }
    for (index, item) in group.items.enumerated().dropFirst(group.confirmed.count) {
      let text = storedTextEdits[item.id] ?? item.text
      guard let remaining = itemStates[item.id]?.submitted, remaining >= 0 else { return false }
      let submitted = item.videoSource?.compose(text) ?? text
      if !ThreadPublishCoordinator.isItemSupported(
        item, index: index, submittedText: submitted, remaining: remaining,
        mediaPolicy: mediaPolicy)
      {
        return false
      }
    }
    return true
  }
  private func publishChangedEdits(from old: [UUID: String], to new: [UUID: String]) {
    for (index, item) in group.items.enumerated() where old[item.id] != new[item.id] {
      let text = new[item.id] ?? item.text
      textSlots.publish(item.id, text)
      if index >= group.confirmed.count {
        updateLength(for: item.id, text: text, videoSource: item.videoSource)
      }
    }
  }

  private func syncItemSlots(previousItems: [Draft]) {
    let currentIDs = Set(group.items.map(\.id))
    for item in previousItems where !currentIDs.contains(item.id) {
      textSlots.publish(item.id, "")
      remainingSlots.publish(item.id, PostLength.limit)
      itemStates[item.id] = nil
    }
    for (index, item) in group.items.enumerated() {
      let text = storedTextEdits[item.id] ?? item.text
      textSlots.publish(item.id, text)
      if index < group.confirmed.count {
        itemStates[item.id] = nil
        remainingSlots.publish(item.id, nil)
      } else {
        updateLength(for: item.id, text: text, videoSource: item.videoSource)
      }
    }
    pendingLengthIDs.removeAll { itemStates[$0] == nil }
  }

  private func updateLength(
    for id: UUID, text: String, videoSource: DraftVideoSource?, prioritize: Bool = false
  ) {
    let input = PartInput(text: text, videoSource: videoSource)
    guard itemStates[id]?.input != input else { return }
    pendingLengthIDs.removeAll { $0 == id }
    if let measureLongRemaining, input.needsBackgroundCount {
      itemStates[id] = PartLengthState(input: input)
      remainingSlots.publish(id, nil)
      if prioritize { pendingLengthIDs.insert(id, at: 0) } else { pendingLengthIDs.append(id) }
      startLengthWorkerIfNeeded(using: measureLongRemaining)
    } else {
      let raw = measureRemaining(text)
      let submitted = videoSource?.compose(text) ?? text
      itemStates[id] = PartLengthState(
        input: input, raw: raw, submitted: submitted == text ? raw : measureRemaining(submitted))
      remainingSlots.publish(id, raw)
    }
  }

  func cancelLengthWork() {
    lengthTask?.cancel()
    lengthTask = nil
    pendingLengthIDs.removeAll()
    itemStates.removeAll()
  }

  func clearPendingEdit(for id: UUID) {
    guard storedTextEdits[id] != nil else { return }
    let oldEdits = storedTextEdits
    withMutation(keyPath: \.textEdits) {
      _ = storedTextEdits.removeValue(forKey: id)
      _ = storedEditBases.removeValue(forKey: id)
    }
    publishChangedEdits(from: oldEdits, to: storedTextEdits)
    refreshDerivedState()
  }

  private func nextLengthJob() -> (id: UUID, input: PartInput)? {
    while !pendingLengthIDs.isEmpty {
      let id = pendingLengthIDs.removeFirst()
      if let state = itemStates[id], state.raw == nil { return (id, state.input) }
    }
    return nil
  }

  // One worker per thread. A later edit replaces its queued ID. An in-flight
  // result is valid only for the same part, text and attached video source.
  private func startLengthWorkerIfNeeded(using measure: @escaping @Sendable (String) async -> Int) {
    guard lengthTask == nil else { return }
    lengthTask = Task { [weak self] in
      defer { if !Task.isCancelled { self?.lengthTask = nil } }
      while !Task.isCancelled, let job = self?.nextLengthJob() {
        let (raw, submitted) = await job.input.counts(using: measure)
        guard !Task.isCancelled, let self, self.itemStates[job.id]?.input == job.input else {
          continue
        }
        self.itemStates[job.id] = PartLengthState(input: job.input, raw: raw, submitted: submitted)
        self.remainingSlots.publish(job.id, raw)
        self.refreshDerivedState()
      }
    }
  }

  private func refreshDerivedState() {
    let nextUnsaved = !storedTextEdits.isEmpty
    if nextUnsaved != hasUnsavedText { hasUnsavedText = nextUnsaved }
    // Auto-discard applies only when the saved thread itself is blank; emptying a previously
    // non-empty saved thread to whitespace must still ask before closing.
    let nextNeedsCloseConfirmation =
      (!computeIsEmpty() || !savedIsEmpty) && (nextUnsaved || hasUnsavedContinuation)
    if nextNeedsCloseConfirmation != needsCloseConfirmation {
      needsCloseConfirmation = nextNeedsCloseConfirmation
    }
    let nextEmptyPart = computeEmptyPart()
    if nextEmptyPart != emptyPart { emptyPart = nextEmptyPart }
    let nextCanPublish = computeCanPublish()
    if nextCanPublish != canPublish { canPublish = nextCanPublish }
  }
  private static func isBlank(_ thread: ThreadDraft) -> Bool {
    thread.confirmed.isEmpty
      && thread.items.allSatisfy {
        isBlankText($0.text) && $0.allAttachments.isEmpty && $0.poll == nil
      }
  }
  public func finishEditing() async -> Bool {
    if isEmpty {
      if savedIsEmpty {
        discardTextChanges()
        await discardEmptyDraft()
        return deleted
      }
      // Never delete a previously non-empty saved thread automatically when emptied.
      return false
    }
    if group.revision == nil {
      do { _ = try await save(group) } catch { return false }
    } else {
      guard await saveTextChanges() else { return false }
    }
    hasUnsavedContinuation = false
    return true
  }
  /// Discards unsaved work when leaving the editor: removes the whole local draft (and its
  /// unreferenced attachment files) when never explicitly saved, or drops only unsaved inline
  /// text edits when returning to an already-saved thread.
  @discardableResult
  public func discardOnClose() async -> Bool {
    discardTextChanges()
    if hasUnsavedContinuation && group.confirmed.isEmpty {
      if group.revision == nil {
        let files = group.items.flatMap(\.allAttachments)
        await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: attachments)
        cancelLengthWork()
        hasUnsavedContinuation = false
        deleted = true
        return true
      }
      await deleteLocalDraft()
      return deleted
    }
    await discardEmptyDraft()
    return true
  }
  public func discardEmptyDraft() async {
    guard isEmpty, savedIsEmpty, !sendDelay.locksEditing, canEdit else { return }
    if !storedTextEdits.isEmpty { discardTextChanges() }
    await deleteLocalDraft()
  }

  public func url(for attachment: DraftAttachment) -> URL? {
    try? attachments.url(for: attachment, owner: owner.id)
  }
  private var editedGroup: ThreadDraft {
    var next = group
    for index in next.items.indices where index >= next.confirmed.count {
      if let text = storedTextEdits[next.items[index].id] { next.items[index].text = text }
    }
    return next
  }
  public let publishingAvailable: Bool
  public let mediaPolicy: PostMediaPolicy
  @ObservationIgnored let threads: any ThreadDraftStoring
  @ObservationIgnored private let drafts: any DraftStoring
  @ObservationIgnored let attachments: any AttachmentStoring
  @ObservationIgnored let coordinator: ThreadPublishCoordinator
  @ObservationIgnored let mentions: (any MentionSuggesting)?
  @ObservationIgnored private let uploads: PostUploadAvailability
  @ObservationIgnored var generation = UUID()
  var lastAddedPartID: UUID?

  public convenience init(
    owner: AccountRef, group: ThreadDraft? = nil, threads: any ThreadDraftStoring,
    drafts: any DraftStoring, attachments: any AttachmentStoring,
    coordinator: ThreadPublishCoordinator,
    publishingAvailable: Bool, mentions: (any MentionSuggesting)? = nil,
    mediaPolicy: PostMediaPolicy = .ordinary,
    uploads: PostUploadAvailability = PostUploadAvailability(gif: true, video: true)
  ) {
    self.init(
      owner: owner, group: group, threads: threads, drafts: drafts, attachments: attachments,
      coordinator: coordinator, publishingAvailable: publishingAvailable, mentions: mentions,
      mediaPolicy: mediaPolicy, uploads: uploads,
      measureRemaining: nil, measureLongRemaining: { PostLength.remaining($0) })
  }

  package init(
    owner: AccountRef, group: ThreadDraft? = nil, threads: any ThreadDraftStoring,
    drafts: any DraftStoring, attachments: any AttachmentStoring,
    coordinator: ThreadPublishCoordinator,
    publishingAvailable: Bool, mentions: (any MentionSuggesting)? = nil,
    mediaPolicy: PostMediaPolicy = .ordinary,
    uploads: PostUploadAvailability = PostUploadAvailability(gif: true, video: true),
    measureRemaining: ((String) -> Int)?,
    measureLongRemaining: (@Sendable (String) async -> Int)? = nil
  ) {
    self.owner = owner
    sendDelay = SendDelayController(owner: owner)
    self.group =
      group
      ?? ThreadDraft(
        owner: owner.id,
        items: (0..<2).map { _ in
          Draft(owner: owner.id, target: .newPost, text: "")
        })
    hasUnsavedContinuation = group.map { $0.revision == nil && !Self.isBlank($0) } ?? false
    self.threads = threads
    self.drafts = drafts
    self.attachments = attachments
    self.coordinator = coordinator
    self.publishingAvailable = publishingAvailable
    self.mentions = mentions
    self.mediaPolicy = mediaPolicy
    self.uploads = uploads
    self.measureRemaining = measureRemaining ?? { PostLength.remaining($0) }
    self.measureLongRemaining = measureLongRemaining
    syncItemSlots(previousItems: [])
    refreshDerivedState()
  }

  deinit { lengthTask?.cancel() }
  public var isRunning: Bool { publication?.phase.isRunning == true }
  public var canEdit: Bool {
    guard !busy, !isRunning, group.revision != nil, !deleted else { return false }
    switch publication?.phase {
    case .uncertain?, .needsVerification?: return false
    default: return true
    }
  }
  public var canAdd: Bool { canEdit && group.items.count < ThreadDraft.maximumItems }
  /// The first unsent item after the root that still carries creation options. Publishing is
  /// blocked until its options are removed; the item editor offers that action.
  public var optionsBlockedPart: (index: Int, id: UUID)? {
    for (index, item) in group.items.enumerated()
    where index > 0 && index >= group.confirmed.count && !item.options.isDefault {
      return (index, item.id)
    }
    return nil
  }
  public func invalidate() {
    sendDelay.cancel()
    generation = UUID()
    cancelLengthWork()
    busy = false
  }

  public func observe() async {
    let ticket = generation
    await reload()
    guard generation == ticket, !Task.isCancelled else { return }
    for await values in await coordinator.updates(owner: owner) {
      guard generation == ticket, !Task.isCancelled else { return }
      if let value = values.first(where: { $0.id == group.id }) { apply(value) }
    }
  }
  public func reload() async {
    guard !busy else { return }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let saved: ThreadDraft
      if group.revision == nil {
        saved = try await threads.save(group, owner: owner)
        // Adopt the committed revision immediately so a restore failure or cancellation never
        // leaves revision == nil (and discard never deletes files with dangling DB rows).
        if group.id == saved.id, group.owner == saved.owner {
          group = saved
        }
      } else {
        saved = try await threads.read(group.id, owner: owner)
      }
      let state = try await coordinator.restore(saved, owner: owner)
      guard generation == ticket, !Task.isCancelled else { return }
      apply(state, allowOverwriteConflict: true)
      failed = false
      conflict = false
    } catch {
      guard generation == ticket else { return }
      failed = true
    }
  }

  private func hasEditConflict(against incoming: ThreadDraft) -> Bool {
    guard !storedTextEdits.isEmpty else { return false }
    for id in storedTextEdits.keys {
      guard let index = incoming.items.firstIndex(where: { $0.id == id }),
        index >= incoming.confirmed.count
      else {
        return true
      }
      let incomingItem = incoming.items[index]
      if let base = storedEditBases[id] {
        if !base.matches(incomingItem) { return true }
      } else if let currentItem = group.items.first(where: { $0.id == id }) {
        if !PartEditBase(currentItem).matches(incomingItem) { return true }
      }
    }
    return false
  }

  func apply(_ value: ThreadPublishSnapshot, allowOverwriteConflict: Bool = false) {
    guard value.owner == owner, value.id == group.id else { return }
    if allowOverwriteConflict {
      externalEditConflict = false
      deferredExternalSnapshot = nil
      if conflict || hasEditConflict(against: value.group) {
        let oldEdits = storedTextEdits
        withMutation(keyPath: \.textEdits) {
          storedTextEdits.removeAll()
          storedEditBases.removeAll()
        }
        publishChangedEdits(from: oldEdits, to: storedTextEdits)
      }
    } else if hasEditConflict(against: value.group) {
      // Another window changed, deleted, or posted a part that holds unsaved local edits.
      // Keep the current group revision and local edits on screen instead of silently rebasing
      // old edits onto the newer revision.
      externalEditConflict = true
      deferredExternalSnapshot = value
      publication = value
      failed = true
      conflict = true
      refreshDerivedState()
      return
    }
    let groupChanged = group != value.group
    group = value.group
    publication = value
    if !groupChanged {
      syncItemSlots(previousItems: group.items)
      refreshDerivedState()
    }
  }

  /// Saves current unsaved thread edits as a brand-new local thread draft without touching the
  /// conflicted original thread.
  @discardableResult
  public func saveCopyAsNewThread() async -> ThreadDraft? {
    guard !busy else { return nil }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    let items = editedGroup.items.enumerated().map { index, item in
      Draft(
        owner: owner.id, target: .newPost, text: item.text, attachments: item.attachments,
        options: index == 0 ? item.options : .default, videoSource: item.videoSource)
    }
    let copy = ThreadDraft(owner: owner.id, items: items)
    do {
      return try await threads.save(copy, owner: owner)
    } catch {
      if generation == ticket { failed = true }
      return nil
    }
  }

  public func editor(for id: UUID) -> ComposerModel? {
    guard !externalEditConflict, canEdit,
      let index = group.items.firstIndex(where: { $0.id == id }),
      index >= group.confirmed.count
    else { return nil }
    return ComposerModel(
      owner: owner, draft: editedGroup.items[index], drafts: drafts,
      attachments: attachments, mentionSource: mentions, threadMediaPolicy: mediaPolicy,
      uploads: uploads,
      allowsThreadRootOptions: index == 0 && editedGroup.confirmed.isEmpty,
      saveDraft: { [weak self] value in
        guard let self else { throw DraftError.superseded }
        return try await self.saveEdited(value)
      })
  }
  private func saveEdited(_ item: Draft) async throws -> Draft {
    guard !externalEditConflict, canEdit,
      let index = group.items.firstIndex(where: { $0.id == item.id }),
      index >= group.confirmed.count, item.revision == group.items[index].revision,
      item.threadID == group.id
    else { throw DraftError.changed }
    storedEditBases.removeValue(forKey: item.id)
    textEdits.removeValue(forKey: item.id)
    var next = group
    next.items[index] = item
    let saved = try await save(next)
    guard let result = saved.items.first(where: { $0.id == item.id }) else {
      throw DraftError.changed
    }
    return result
  }
  private func reconcileCommittedEdits(capturedEdits: [UUID: String], saved: ThreadDraft) {
    let oldEdits = storedTextEdits
    var nextEdits = storedTextEdits
    var nextBases = storedEditBases
    let itemsByID = Dictionary(uniqueKeysWithValues: saved.items.map { ($0.id, $0) })
    for (id, capturedText) in capturedEdits {
      if nextEdits[id] == capturedText {
        nextEdits.removeValue(forKey: id)
        nextBases.removeValue(forKey: id)
      } else if let currentText = nextEdits[id], let savedItem = itemsByID[id] {
        if currentText == savedItem.text {
          nextEdits.removeValue(forKey: id)
          nextBases.removeValue(forKey: id)
        } else {
          nextBases[id] = PartEditBase(savedItem)
        }
      }
    }
    for id in Array(nextEdits.keys) where capturedEdits[id] == nil {
      if let savedItem = itemsByID[id] {
        if nextEdits[id] == savedItem.text {
          nextEdits.removeValue(forKey: id)
          nextBases.removeValue(forKey: id)
        } else {
          nextBases[id] = PartEditBase(savedItem)
        }
      }
    }
    if nextEdits != oldEdits || nextBases != storedEditBases {
      withMutation(keyPath: \.textEdits) {
        storedTextEdits = nextEdits
        storedEditBases = nextBases
      }
      publishChangedEdits(from: oldEdits, to: storedTextEdits)
      refreshDerivedState()
    }
  }

  private func save(_ proposed: ThreadDraft) async throws -> ThreadDraft {
    if externalEditConflict {
      failed = true
      conflict = true
      throw DraftError.changed
    }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    let capturedEdits = storedTextEdits
    var next = proposed
    for index in next.items.indices where index >= next.confirmed.count {
      if let text = capturedEdits[next.items[index].id] { next.items[index].text = text }
    }
    next.updatedAt = Date()
    do {
      let saved = try await threads.save(next, owner: owner, cleaningWith: attachments)
      // Adopt the committed revision before awaiting restore so a restore failure or
      // cancellation never loses the saved revision.
      if group.id == saved.id, group.owner == saved.owner {
        group = saved
        reconcileCommittedEdits(capturedEdits: capturedEdits, saved: saved)
      }
      let state = try await coordinator.restore(saved, owner: owner)
      guard generation == ticket, !Task.isCancelled else { throw DraftError.superseded }
      apply(state)
      failed = false
      conflict = false
      return saved
    } catch {
      if generation == ticket {
        failed = true
        conflict = error as? DraftError == .changed
      }
      throw error
    }
  }
  /// Structural edits show at once; the save follows, and a failed save restores the saved
  /// thread with its notice.
  @discardableResult
  func change(_ next: ThreadDraft) async -> Bool {
    let before = group
    group = next
    do {
      _ = try await save(next)
      return true
    } catch {
      if group == next { group = before }
      return false
    }
  }
}
