public import Foundation
import RoostApplication
public import RoostDomain
public import RoostIdentity

extension ThreadComposerModel {
  @discardableResult
  public func add() async -> UUID? {
    guard canAdd else { return nil }
    let added = Draft(owner: owner.id, target: .newPost, text: "")
    var next = group
    next.items.append(added)
    addingPartInFlight = true
    defer { addingPartInFlight = false }
    guard await change(next) else {
      clearPendingEdit(for: added.id)
      return nil
    }
    guard group.items.contains(where: { $0.id == added.id }) else { return nil }
    lastAddedPartID = added.id
    return added.id
  }

  public func remove(_ offsets: IndexSet) async {
    guard canEdit, !offsets.isEmpty,
      offsets.allSatisfy({
        group.items.indices.contains($0)
          && $0 >= group.confirmed.count
      }), group.items.count > offsets.count
    else { return }
    var next = group
    for index in offsets.sorted(by: >) { next.items.remove(at: index) }
    await change(next)
  }

  public func move(_ offsets: IndexSet, to destination: Int) async {
    guard canEdit, !offsets.isEmpty, destination >= group.confirmed.count,
      destination <= group.items.count,
      offsets.allSatisfy({ group.items.indices.contains($0) && $0 >= group.confirmed.count })
    else { return }
    var next = group
    let values = offsets.sorted().map { next.items[$0] }
    for index in offsets.sorted(by: >) { next.items.remove(at: index) }
    let insertion = destination - offsets.filter { $0 < destination }.count
    next.items.insert(contentsOf: values, at: insertion)
    await change(next)
  }

  public func start() async {
    guard await saveTextChanges(), canPublish else { return }
    hasUnsavedContinuation = false
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let state = try await coordinator.start(group, owner: owner)
      guard generation == ticket else { return }
      apply(state)
      failed = false
    } catch {
      guard generation == ticket else { return }
      failed = true
      conflict = error as? DraftError == .changed
    }
  }

  public func stopAfterCurrent() async { await coordinator.stop(group.id, owner: owner) }

  public func recover(_ post: PostIdentity, attempt: UUID) async {
    await resolve {
      try await coordinator.recover(group, candidate: post, attempt: attempt, owner: owner)
    }
  }

  public var pendingUncertainAcknowledgement: ThreadUncertainAcknowledgement? {
    guard let publication, publication.owner == owner,
      case .uncertain(let attempt) = publication.phase,
      let groupRevision = group.revision,
      let nextItem = group.nextItem
    else { return nil }
    return ThreadUncertainAcknowledgement(
      owner: owner, groupID: group.id, groupRevision: groupRevision,
      nextItemID: nextItem.id, nextItemRevision: nextItem.revision, attempt: attempt)
  }

  public func acknowledgeNotSent(_ confirmation: ThreadUncertainAcknowledgement) async {
    guard confirmation.owner == owner, confirmation == pendingUncertainAcknowledgement else {
      failed = true
      conflict = true
      return
    }
    let targetGroup = group
    await resolve {
      try await coordinator.acknowledgeNotSent(
        targetGroup, attempt: confirmation.attempt, owner: confirmation.owner)
    }
  }

  public func acknowledgeNotSent(attempt: UUID) async {
    guard let current = pendingUncertainAcknowledgement, current.attempt == attempt else {
      failed = true
      conflict = true
      return
    }
    await acknowledgeNotSent(current)
  }

  private func resolve(_ action: () async throws -> ThreadPublishSnapshot) async {
    guard !busy, !isRunning else { return }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let state = try await action()
      guard generation == ticket else { return }
      apply(state)
      failed = false
      conflict = false
    } catch {
      if generation == ticket { failed = true }
    }
  }

  public func deleteLocalDraft(expected: ThreadDraft? = nil) async {
    guard canEdit else { return }
    if let expected, expected != group {
      failed = true
      conflict = true
      return
    }
    let target = expected ?? group
    guard target.revision != nil else { return }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let files = try await threads.delete(target, owner: owner)
      await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: attachments)
      if generation == ticket {
        cancelLengthWork()
        hasUnsavedContinuation = false
        deleted = true
      }
    } catch {
      if generation == ticket {
        failed = true
        conflict = error as? DraftError == .changed
      }
    }
  }
}

nonisolated enum ThreadComposerScrollAnchor: Equatable, Sendable {
  case top
  case center
  case bottom
}

nonisolated struct ThreadComposerVerticalSpan: Equatable, Sendable {
  let minY: Double
  let maxY: Double
  var height: Double { max(0, maxY - minY) }
}

nonisolated struct ThreadComposerListViewport: Equatable, Sendable {
  let top: Double
  let bottom: Double
  static let zero = ThreadComposerListViewport(top: 0, bottom: 0)
  var visibleRange: ClosedRange<Double> { top...max(top, bottom) }
}

/// Stores measured row and editor spans off `@Observable` state so scrolling never invalidates
/// `ThreadComposerView.body`.
@MainActor final class ThreadComposerGeometryStore {
  var visibleRange: ClosedRange<Double> = 0...0
  var editorSpans: [UUID: ThreadComposerVerticalSpan] = [:]
  var rowSpans: [UUID: ThreadComposerVerticalSpan] = [:]
  var footerSpan: ThreadComposerVerticalSpan?

  func clear(_ id: UUID) {
    editorSpans.removeValue(forKey: id)
    rowSpans.removeValue(forKey: id)
  }
}

nonisolated enum ThreadComposerScrollPolicy {
  /// Decides whether and how to scroll the thread list so the focused part's text field and
  /// remaining count stay visible above the bottom tools without fighting caret tracking on
  /// tall multi-line drafts.
  static func anchor(
    editorSpan: ThreadComposerVerticalSpan?,
    rowSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> ThreadComposerScrollAnchor? {
    let viewportHeight = visibleRange.upperBound - visibleRange.lowerBound
    guard viewportHeight > 0 else { return nil }
    guard let editor = editorSpan else { return .center }
    let tolerance = 1.0
    if editor.minY >= visibleRange.lowerBound - tolerance
      && editor.maxY <= visibleRange.upperBound + tolerance
    {
      return nil
    }
    if editor.height > viewportHeight {
      if editor.maxY > visibleRange.lowerBound && editor.minY < visibleRange.upperBound {
        return nil
      }
      return editor.maxY <= visibleRange.lowerBound ? .top : .bottom
    }
    let rowHeight = rowSpan?.height ?? editor.height
    if rowHeight <= viewportHeight {
      return editor.minY < visibleRange.lowerBound ? .top : .bottom
    }
    return .top
  }

  /// Returns the part ID whose focus/position should be restored after closing the detail sheet,
  /// only if the part still exists and remains editable.
  static func resumedPartID(
    previousFocusedID: UUID?,
    itemIDs: [UUID],
    confirmedCount: Int,
    canEdit: Bool
  ) -> UUID? {
    guard canEdit, let previousFocusedID,
      let index = itemIDs.firstIndex(of: previousFocusedID),
      index >= confirmedCount
    else { return nil }
    return previousFocusedID
  }

  /// Returns whether revealing the section footer at the bottom still leaves room for the
  /// newly added part's editor and remaining count inside the viewport.
  static func canRevealFooterWithEditor(
    editorSpan: ThreadComposerVerticalSpan?,
    footerSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> Bool {
    let viewportHeight = visibleRange.upperBound - visibleRange.lowerBound
    guard viewportHeight > 0, let editorSpan else { return false }
    if let footerSpan {
      return footerSpan.maxY - editorSpan.minY <= viewportHeight + 1.0
    }
    return editorSpan.height < viewportHeight * 0.75
  }

  static let addPartRowID = "thread-add-part-row"
  static let emptyPartFooterID = "thread-empty-part-footer"

  /// Computes the `UnitPoint.y` for scrolling the trailing "Add to thread…" row so the section footer
  /// below it clears `visibleRange.upperBound` (above the bottom tools and keyboard).
  static func footerRevealAnchorY(
    footerSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> Double {
    let viewportHeight = visibleRange.upperBound - visibleRange.lowerBound
    guard viewportHeight > 0 else { return 0.85 }
    let rowHeight = 44.0
    let neededBelow = (footerSpan?.height ?? 44.0) + 28.0
    let raw = 1.0 - neededBelow / max(1.0, viewportHeight - rowHeight)
    return min(0.85, max(0.0, raw))
  }

  /// Returns whether the empty-part footer is still unmeasured or clipped below `visibleRange`.
  static func needsFooterReveal(
    footerSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> Bool {
    guard let footerSpan else { return true }
    return footerSpan.maxY > visibleRange.upperBound + 0.5
  }

  /// Returns the part ID to focus after adding a part, or `nil` when editing is currently
  /// unavailable.
  static func postAddFocusID(
    addedID: UUID?,
    canEdit: Bool,
    locksEditing: Bool,
    itemIDs: [UUID],
    confirmedCount: Int
  ) -> UUID? {
    guard !locksEditing else { return nil }
    return resumedPartID(
      previousFocusedID: addedID,
      itemIDs: itemIDs,
      confirmedCount: confirmedCount,
      canEdit: canEdit
    )
  }
}
