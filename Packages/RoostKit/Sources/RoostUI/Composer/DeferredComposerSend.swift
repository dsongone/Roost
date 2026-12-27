import Foundation
import RoostDomain
import RoostIdentity

nonisolated struct ComposerSendIntent: Equatable, Sendable {
  let owner: AccountRef
  let id: UUID
  let target: DraftTarget
  let text: String
  let attachments: [DraftAttachment]
  let poll: DraftPoll?
  let options: DraftPostOptions
  let videoSource: DraftVideoSource?

  @MainActor init(_ model: ComposerModel) {
    owner = model.owner
    id = model.draft.id
    target = model.target
    text = model.text
    attachments = Self.normalizedAttachments(model.attachments)
    poll = Self.normalizedPoll(model.poll)
    options = model.options
    videoSource = model.videoSource
  }

  init(_ draft: Draft, owner: AccountRef, text: String) {
    self.owner = owner
    id = draft.id
    target = draft.target
    self.text = text
    attachments = Self.normalizedAttachments(draft.attachments)
    poll = Self.normalizedPoll(draft.poll)
    options = draft.options
    videoSource = draft.videoSource
  }

  private static func normalizedAttachments(_ values: [DraftAttachment]) -> [DraftAttachment] {
    values.map { attachment in
      var copy = attachment
      copy.upload = nil
      return copy
    }
  }

  private static func normalizedPoll(_ value: DraftPoll?) -> DraftPoll? {
    guard var poll = value else { return nil }
    for index in poll.choices.indices {
      poll.choices[index].image?.upload = nil
    }
    return poll
  }
}

extension ComposerModel {
  func requestPost(
    intent: ComposerSendIntent? = nil, after delay: PostSendDelay,
    confirmed: @escaping @MainActor () -> Void
  ) {
    guard canPost, !sendDelay.locksEditing else { return }
    let captured = intent ?? ComposerSendIntent(self)
    guard ComposerSendIntent(self) == captured else { return }
    if delay == .off {
      immediateSendPending = true
      Task {
        immediateSendPending = false
        if await post(confirmedIntent: captured) { confirmed() }
      }
      return
    }
    sendDelay.start(
      owner: owner, delay: delay,
      prepare: { [weak self] in
        guard let self, self.canPost, ComposerSendIntent(self) == captured else { return false }
        return await self.save()
      },
      valid: { [weak self] in
        guard let self else { return false }
        return self.canPost && !self.edited && ComposerSendIntent(self) == captured
      },
      send: { [weak self] in
        guard let self else { return }
        if await self.post(confirmedIntent: captured), self.sendDelay.owns(self.owner) {
          confirmed()
        }
      })
  }
}

extension ThreadComposerModel {
  var allowsSendDelay: Bool { group.confirmed.isEmpty && canEdit }
  func requestStart(after delay: PostSendDelay) {
    guard canPublish, !sendDelay.locksEditing else { return }
    // Only a wholly unsent group has one delay. A confirmed prefix cannot be retracted.
    if delay == .off || !allowsSendDelay {
      Task { await start() }
      return
    }
    let owner = self.owner
    let intent = group.items.map { ComposerSendIntent($0, owner: owner, text: text(for: $0.id)) }
    var prepared: ThreadDraft?
    sendDelay.start(
      owner: owner, delay: delay,
      prepare: { [weak self] in
        guard let self, self.canPublish, await self.saveTextChanges(), self.textEdits.isEmpty,
          self.group.items.map({ ComposerSendIntent($0, owner: owner, text: $0.text) }) == intent
        else { return false }
        prepared = self.group
        return true
      },
      valid: { [weak self] in
        guard let self else { return false }
        return self.canPublish && self.group == prepared && self.textEdits.isEmpty
      }, send: { [weak self] in await self?.start() })
  }
}
