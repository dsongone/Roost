public import Foundation
import RoostApplication
public import RoostDomain
import RoostMedia

public nonisolated enum ComposerPollRequirement: Equatable, Sendable {
  case needsText
  case emptyChoice

  /// Returns the highest-priority requirement blocking a poll from posting so the section header
  /// explains why Post is disabled without stacking two notices on the first screen.
  public static func primary(text: String, poll: DraftPoll) -> Self? {
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return .needsText
    }
    if !poll.isImagePoll,
      poll.choices.contains(where: {
        $0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    {
      return .emptyChoice
    }
    return nil
  }
}

public nonisolated enum ComposerPollFocusPolicy {
  /// Keeps keyboard focus on an adjacent choice when removing the currently focused choice;
  /// removing an unfocused choice leaves focus unchanged.
  public static func nextFocusedChoiceAfterRemoval(
    removingID: UUID,
    focusedID: UUID?,
    choiceIDs: [UUID]
  ) -> UUID? {
    guard focusedID == removingID else { return focusedID }
    guard let index = choiceIDs.firstIndex(of: removingID) else { return nil }
    var remaining = choiceIDs
    remaining.remove(at: index)
    guard !remaining.isEmpty else { return nil }
    return remaining[min(index, remaining.count - 1)]
  }
}

extension ComposerModel {
  func waitForPublication() async -> Bool {
    guard let publishing else { return false }
    for await snapshots in await publishing.updates(owner: owner) {
      guard !Task.isCancelled else { return false }
      guard let snapshot = snapshots.first(where: { $0.id == draft.id }) else { continue }
      applyPublication(snapshot)
      if !snapshot.phase.isRunning {
        if case .completed = snapshot.phase { return true }
        return false
      }
    }
    return false
  }

  func applyPublication(_ snapshot: PublishTaskSnapshot) {
    guard snapshot.owner == owner, snapshot.id == draft.id else { return }
    let isUncertainBarrier =
      snapshot.phase == .failed(.publishing) && snapshot.dispatched
      && snapshot.refusalCodes.isEmpty
    let isStaleNonReceiptTerminal: Bool = {
      guard !snapshot.phase.isRunning,
        let snapshotRev = snapshot.draft.revision,
        let currentRev = draft.revision,
        snapshotRev != currentRev
      else { return false }
      switch snapshot.phase {
      case .completed, .confirmedEarlier, .needsVerification:
        return false
      case .failed where isUncertainBarrier:
        return false
      case .failed, .cancelled, .interrupted:
        if isEarlierRevision(snapshotRev, than: currentRev) { return true }
        return postState != .posting && publication?.attempt != snapshot.attempt
      default:
        return false
      }
    }()
    if isStaleNonReceiptTerminal { return }
    let allowDraftUpdate = shouldAdoptDraft(snapshot.draft, for: snapshot)
    publication = snapshot
    retainProgress(snapshot.draft, allowDraftUpdate: allowDraftUpdate)
    switch snapshot.phase {
    case .preparing, .uploading, .metadata, .publishing, .verifying: postState = .posting
    case .needsVerification(let post): postState = .needsVerification(post)
    case .completed(let post):
      // Another editor may have submitted this draft while this window kept local changes.
      // Confirmation applies to the submitted snapshot, never to those unsaved edits.
      edited = hasUnsavedDifferences(from: snapshot.draft)
      postState = .posted(post)
    case .confirmedEarlier(let post):
      edited = hasUnsavedDifferences(from: snapshot.draft)
      postState = .confirmedEarlier(post)
    case .failed(let stage): postState = .failed(stage)
    case .cancelled: postState = .cancelled
    case .interrupted(let reason): postState = .interrupted(reason)
    }
  }

  private func shouldAdoptDraft(_ saved: Draft, for snapshot: PublishTaskSnapshot) -> Bool {
    guard let savedRev = saved.revision, let currentRev = draft.revision,
      savedRev != currentRev
    else { return true }
    if isEarlierRevision(savedRev, than: currentRev) { return false }
    if snapshot.phase.isRunning { return true }
    switch snapshot.phase {
    case .completed, .confirmedEarlier, .needsVerification:
      return saved.updatedAt >= draft.updatedAt
    case .failed(.publishing) where snapshot.dispatched && snapshot.refusalCodes.isEmpty:
      return saved.updatedAt >= draft.updatedAt
    default:
      return postState == .posting || publication?.attempt == snapshot.attempt
    }
  }

  public func attachmentUploadState(for attachment: DraftAttachment)
    -> ComposerAttachmentUploadState
  {
    attachmentUploadState(for: attachment, canPost: canPost)
  }

  func displayAttachmentUploadState(for attachment: DraftAttachment)
    -> ComposerAttachmentUploadState
  {
    attachmentUploadState(for: attachment, canPost: displayCanPost)
  }

  private func attachmentUploadState(
    for attachment: DraftAttachment, canPost: @autoclosure () -> Bool
  )
    -> ComposerAttachmentUploadState
  {
    let state = ComposerAttachmentUploadState.resolve(
      attachment: attachment,
      draftID: draft.id,
      draftOwner: draft.owner,
      owner: owner,
      publication: publication,
      expectedCategory: uploads.category(attachment, .post),
      canRetry: false,
      sendDelayActive: sendDelay.isWaiting || sendDelay.phase == .paused)
    guard case .failed = state else { return state }
    return .failed(canRetry: canPost() && !sendDelay.locksEditing)
  }

  public func cancelPost() async {
    _ = await publishing?.cancel(draft.id, owner: owner)
  }

  var canReviewPublication: Bool {
    postState == .failed(.publishing) && outcomeIsUnknown
      && !checkingPublication && !importing && !selectingAttachments && !editingMedia
      && saveState != .saving && (!edited || canSave)
  }

  /// Leaving to inspect X preserves both new edits and the unresolved publication claim.
  /// A successful handoff never means the post was absent or may be sent again.
  func prepareForPublicationReview() async -> Bool {
    guard canReviewPublication, let attempt = publication?.publicationAttempt else { return false }
    if edited {
      guard await save(), !edited else { return false }
    }
    do {
      try await drafts.validateOwner(owner)
      try Task.checkCancellation()
      return canReviewPublication && !edited && publication?.publicationAttempt == attempt
    } catch { return false }
  }

  func finishReviewedReply(attempt: UUID) async -> Bool {
    guard isReplyTarget, canReviewPublication, publication?.publicationAttempt == attempt,
      let publishing, await prepareForPublicationReview(),
      publication?.publicationAttempt == attempt, let revision = draft.revision
    else { return false }
    checkingPublication = true
    defer { checkingPublication = false }
    do {
      try await publishing.finishReviewedReply(
        draft.id, owner: owner, revision: revision, attempt: attempt)
      return true
    } catch {
      return false
    }
  }

  /// An explicit person-checked boundary, never invoked automatically by retry or reopening.
  public func acknowledgePostReview() async {
    guard postState == .failed(.publishing), let publishing,
      let attempt = publication?.publicationAttempt
    else { return }
    do {
      guard
        let saved = try await publishing.acknowledgeUncertainPost(
          draft.id, owner: owner, attempt: attempt)
      else { return }
      retainProgress(saved)
      publication = nil
      postState = .idle
    } catch {
      postState = .failed(.publishing)
    }
  }
}
