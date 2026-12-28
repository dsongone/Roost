public import Foundation
public import Observation
public import RoostApplication
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
public import RoostMedia
import RoostPlatform
import RoostText

/// Edits one draft. Saving carries the revision the editor started from, so a newer save made
/// elsewhere is reported as a conflict and the text on screen is kept. Attachments are copied
/// into the account's attachment directory before they join the draft. Posting saves the draft
/// first and sends it through the account's publish coordinator; only a post X confirmed removes
/// the draft. HEIF/HEIC photos are prepared as JPEG; unsupported attachments stay drafts.
/// What the editor shows about the post being answered or quoted. It is display only and not
/// stored with the draft, which keeps just the target's identity.
public nonisolated struct ComposeContext: Sendable, Equatable {
  /// The post as its quote card shows it: a reply's target above the account that answers it,
  /// a quote's card under the text. Nil when the editor opens without one, such as a saved draft.
  public let post: QuoteRowModel?
  public init(post: QuoteRowModel? = nil) { self.post = post }
  /// The author's handle, without the @.
  public var author: String? { post?.username }
}

extension ComposeContext {
  /// The post a row shows, carried into the editor so the reply's target and the quote's card
  /// read as they do in the timeline.
  nonisolated init(_ post: PostRowModel) {
    self.init(
      post: QuoteRowModel(
        id: post.id, author: post.author?.name, text: post.text, available: post.available,
        username: post.author?.username, createdAt: post.createdAt, revision: post.revision,
        mediaWarning: post.mediaWarning, possiblySensitive: post.possiblySensitive,
        restrictions: post.restrictions, authorAvatar: post.author?.avatar,
        authorVerified: post.author?.verified, media: post.media,
        textDocument: post.textDocument, language: post.language))
  }
}

/// A temporary copy returned by the photo picker. The composer deletes it after import,
/// including when the editor closes or the captured session is no longer current.
public nonisolated struct ComposerPickedAttachment: Sendable {
  public let url: URL
  public let contentType: String?
  public init(url: URL, contentType: String?) {
    self.url = url
    self.contentType = contentType
  }
}

public enum ComposerPrimaryAction: Sendable, Equatable {
  case post
  case schedule(Date)
}

@MainActor @Observable
public final class ComposerModel {
  var sendDelay: SendDelayController
  var hasMarkedText = false
  public enum SaveState: Sendable, Equatable { case idle, saving, saved, conflict, failed }
  public enum PostState: Sendable, Equatable {
    case idle, posting
    case posted(PostIdentity)
    case confirmedEarlier(PostIdentity)
    case needsVerification(PostIdentity)
    /// The step that failed; at `publishing` the post may exist on X all the same.
    case failed(PublishStage)
    case cancelled
    case interrupted(MediaTaskInterruption)
  }
  public enum ImportFailure: Sendable, Equatable { case capacity, unavailable, choiceImage }
  public static let maximumAttachments = 4

  public let owner: AccountRef
  public var text: String {
    get { editableText }
    set {
      guard !mediaIntentLocked, !editingMedia, !handedOffToThread, postState != .posting,
        !immediateSendPending, newValue != editableText
      else {
        return
      }
      editableText = newValue
      if !edited { edited = true }
    }
  }
  var editableText: String
  public internal(set) var attachments: [DraftAttachment]
  public internal(set) var poll: DraftPoll?
  public internal(set) var saveState = SaveState.idle
  public internal(set) var postState = PostState.idle
  public internal(set) var publication: PublishTaskSnapshot?
  public internal(set) var movingToX = false
  public internal(set) var scheduleDate: Date?
  public internal(set) var checkingPublication = false
  public internal(set) var importing = false
  public internal(set) var importFailure: ImportFailure?
  public internal(set) var selectingAttachments = false
  public internal(set) var editingMedia = false
  public internal(set) var mediaEditFailed = false
  /// Locks editing and duplicate immediate sends in the runloop turn before `post()` starts.
  var immediateSendPending = false
  /// True once this unsaved post handed its text and attachment files off to a new thread.
  /// Prevents duplicate continuation and stops teardown from deleting transferred files.
  public internal(set) var handedOffToThread = false
  /// Unsaved changes since the last successful save or load.
  public internal(set) var edited = false
  public internal(set) var draft: Draft
  /// The creation options the editor shows; saved with the draft and sent with the post.
  public internal(set) var options: DraftPostOptions
  /// True only for the first item of a thread, which is the observed context that may carry
  /// a reply audience or declaration. Later items keep the default options.
  public let allowsThreadRootOptions: Bool
  /// Another post's video attached through Post Video. Read-only apart from removal.
  public internal(set) var videoSource: DraftVideoSource?
  public var target: DraftTarget { editableTarget }
  var editableTarget: DraftTarget
  public internal(set) var communityContext: CommunityPostingContext?
  public internal(set) var checkingCommunity = false
  public internal(set) var communityReadFailed = false
  @ObservationIgnored var communityTicket = UUID()
  @ObservationIgnored var automaticCommunityRead: (id: UUID, task: Task<Void, Never>)?
  public let communitySource: (any PostCreating)?
  public let communityReader: TimelineReader?
  public let context: ComposeContext?
  public let mentionSource: (any MentionSuggesting)?
  /// X's own completion and GIF search. Nil keeps the composer on local mentions only.
  public let typeaheadSource: (any TypeaheadSearching)?
  public let gifSource: (any GifSearching)?
  @ObservationIgnored let drafts: any DraftStoring
  @ObservationIgnored let store: any AttachmentStoring
  @ObservationIgnored let publishing: PublishCoordinator?
  @ObservationIgnored let threadMediaPolicy: PostMediaPolicy
  @ObservationIgnored let uploads: PostUploadAvailability
  @ObservationIgnored let saveDraft: (@MainActor (Draft) async throws -> Draft)?
  @ObservationIgnored var importTicket = UUID()
  @ObservationIgnored var attachmentCopy: Task<DraftAttachment, any Error>?
  @ObservationIgnored var attachmentBatch: Task<[DraftAttachment?], Never>?
  @ObservationIgnored var mediaEditRequest: ComposerMediaEditRequest?
  @ObservationIgnored var mediaEditInspection: Task<ComposerMediaEditSource, any Error>?
  @ObservationIgnored var mediaEditPreparation: Task<Void, any Error>?
  nonisolated struct AttachmentURLKey: Hashable, Sendable {
    let id: UUID
    let relativePath: String
    let byteCount: Int?
  }
  @ObservationIgnored var attachmentURLCache: [AttachmentURLKey: URL] = [:]
  @ObservationIgnored var observedDraftRevisions: [UUID] = []
  @ObservationIgnored let publicationPlanOwnerID = UUID()
  @ObservationIgnored var cachedPublicationPlan:
    (inputs: PublicationPlanInputs, plan: PublicationPlan)?
  var publicationPlanRevision: UInt64 = 0

  public init(
    owner: AccountRef, draft: Draft? = nil, context: ComposeContext? = nil,
    drafts: any DraftStoring,
    attachments: any AttachmentStoring, publishing: PublishCoordinator? = nil,
    mentionSource: (any MentionSuggesting)? = nil,
    typeaheadSource: (any TypeaheadSearching)? = nil,
    gifSource: (any GifSearching)? = nil,
    communitySource: (any PostCreating)? = nil, communityReader: TimelineReader? = nil,
    threadMediaPolicy: PostMediaPolicy? = nil,
    uploads: PostUploadAvailability = PostUploadAvailability(gif: true, video: true),
    allowsThreadRootOptions: Bool = false,
    saveDraft: (@MainActor (Draft) async throws -> Draft)? = nil
  ) {
    self.owner = owner
    sendDelay = SendDelayController(owner: owner)
    self.context = context
    self.mentionSource = mentionSource
    self.typeaheadSource = typeaheadSource
    self.gifSource = gifSource
    self.communitySource = communitySource
    self.communityReader = communityReader
    let initial = draft ?? Draft(owner: owner.id, target: .newPost, text: "")
    self.draft = initial
    editableTarget = initial.target
    editableText = initial.text
    self.attachments = initial.attachments
    poll = initial.poll
    options = initial.options
    videoSource = initial.videoSource
    self.allowsThreadRootOptions = allowsThreadRootOptions
    self.drafts = drafts
    store = attachments
    self.publishing = publishing
    self.threadMediaPolicy = threadMediaPolicy ?? publishing?.threadMediaPolicy ?? .ordinary
    self.uploads = uploads
    self.saveDraft = saveDraft
    checkingPublication = publishing != nil && initial.revision != nil
    if let revision = initial.revision {
      observedDraftRevisions = [revision]
    }
  }

  public var isThreadItem: Bool { draft.threadID != nil }
  var publicationPlanInputs: PublicationPlanInputs {
    PublicationPlanInputs(
      text: text, target: target, attachments: attachments, poll: poll, options: options,
      videoSource: videoSource, creationIntent: unsentCandidate.creationIntent,
      hasUnsupportedMediaIntents: hasUnsupportedMediaIntents, isThreadItem: isThreadItem,
      allowsThreadRootOptions: allowsThreadRootOptions, mediaPolicy: mediaPolicy,
      hasAnimatedUploader: uploads.gif, hasVideoUploader: uploads.video)
  }

  /// Measuring the text scans it for links, so the plan is kept until one of its inputs changes.
  /// Reading the inputs here still registers each of them with observation.
  var publicationPlan: PublicationPlan {
    publicationPlan(for: publicationPlanInputs)
  }

  func publicationPlan(for inputs: PublicationPlanInputs) -> PublicationPlan {
    if let cachedPublicationPlan, cachedPublicationPlan.inputs == inputs {
      return cachedPublicationPlan.plan
    }
    let plan = inputs.evaluate()
    cachedPublicationPlan = (inputs, plan)
    return plan
  }
  /// The observed creation contexts for a reply audience and content disclosures: a new post,
  /// a reply, a quote or a thread's first item. Community posts, polls, later thread items and
  /// mixed photo/video posts did not observe them, nor did posts with an X GIF, a quoted video or
  /// tagged photos. Independent of the text.
  public var creationOptionsSupported: Bool {
    PublicationPlan.creationOptionsSupported(
      target: target, poll: poll, attachments: attachments, videoSource: videoSource,
      isThreadItem: isThreadItem, allowsThreadRootOptions: allowsThreadRootOptions)
  }
  /// X refused `conversation_control` on a reply with service code 430; the composer does not
  /// offer that choice for a reply. Content declarations were accepted on a reply.
  public var replyAudienceSupported: Bool {
    PublicationPlan.replyAudienceSupported(
      target: target, poll: poll, attachments: attachments, videoSource: videoSource,
      isThreadItem: isThreadItem, allowsThreadRootOptions: allowsThreadRootOptions)
  }
  /// Content declarations are available in every observed option context, including a reply.
  public var canChangeDisclosures: Bool {
    creationOptionsSupported && !mediaIntentLocked && !editingMedia && !handedOffToThread
      && !importing && !selectingAttachments && !checkingPublication
      && postState != .posting && !outcomeIsUnknown
      && saveState != .saving && !isCommunityDraft
  }
  public var canChangeReplyAudience: Bool {
    canChangeDisclosures && replyAudienceSupported
  }
  public enum ReplyAudienceAvailability: Sendable, Equatable {
    case available
    /// X refused a reply audience on a reply with service code 430.
    case reply
    /// Mixed media, a poll, a community post or a later thread item.
    case unsupported
  }
  public var replyAudienceAvailability: ReplyAudienceAvailability {
    if replyAudienceSupported { return .available }
    return isReplyTarget ? .reply : .unsupported
  }
  /// A later thread item may not carry creation options.
  public var isThreadChild: Bool { isThreadItem && !allowsThreadRootOptions }
  /// Options chosen before the draft took a shape that cannot carry them: a part moved from the
  /// thread's start, or a poll, an X GIF or tags added since. Their controls are off then, so the
  /// editor offers to remove them instead of leaving a post that cannot be sent.
  public var canRemoveUnsupportedOptions: Bool {
    !creationOptionsSupported && !options.isDefault && !mediaIntentLocked && !editingMedia
      && !importing && !selectingAttachments && postState != .posting
      && saveState != .saving
  }
  public func removeUnsupportedOptions() {
    guard canRemoveUnsupportedOptions else { return }
    options = .default
    edited = true
  }
  public var replyAudienceChoices: [ReplyPermission] {
    ReplyPermission.allCases
  }
  public var isReplyTarget: Bool {
    if case .reply = target { true } else { false }
  }
  public func setReplyAudience(_ value: ReplyPermission) {
    guard canChangeReplyAudience, options.reply != value else { return }
    options.reply = value
    edited = true
  }
  public func setMadeWithAI(_ value: Bool) {
    guard canChangeDisclosures, options.madeWithAI != value else { return }
    options.madeWithAI = value
    edited = true
  }
  public func setPaidPartnership(_ value: Bool) {
    guard canChangeDisclosures, options.paidPartnership != value else { return }
    options.paidPartnership = value
    edited = true
  }
  public func setWarnings(_ values: [MediaSensitiveWarning], for id: UUID) {
    guard !mediaIntentLocked, !editingMedia, !handedOffToThread, postState != .posting, !importing,
      !selectingAttachments, !isCommunityDraft,
      let index = attachments.firstIndex(where: { $0.id == id })
    else { return }
    let attachment = attachments[index]
    let next = MediaSensitiveWarning.ordered(values)
    let current = attachment.sensitiveWarnings
    // Remote GIF metadata cannot send sensitive warnings; disallow adding them, while still
    // letting legacy saved drafts clear existing warnings.
    guard attachment.supportsSensitiveWarnings || Set(next).isSubset(of: Set(current)) else {
      return
    }
    guard current != next else { return }
    attachments[index].setWarnings(next)
    // A warning is media metadata. A changed warning cannot reuse an upload whose metadata may
    // already describe the old warning; clear the receipt with the edit so save succeeds and
    // the next publish uploads fresh media.
    if let upload = attachments[index].upload,
      (upload.warning?.warnings ?? []) != next
    {
      attachments[index].upload = nil
    }
    edited = true
  }

  public var publishingAvailable: Bool { publishing != nil && !isThreadItem }

  public var isCommunityDraft: Bool { target.communityDestination != nil }
  public var canChangeDestination: Bool {
    scheduleDate == nil && !isThreadItem && (target == .newPost || isCommunityDraft)
      && options.isDefault
      && !mediaIntentLocked && !checkingPublication && !checkingCommunity && !editingMedia
      && !handedOffToThread
      && !importing && !selectingAttachments && saveState != .saving && postState != .posting
      && publication?.publicationAttempt == nil
  }
  public var communityCanPost: Bool {
    guard let target = target.communityDestination else { return true }
    return target.isValid && !checkingCommunity && !communityReadFailed
      && communityContext?.owner == owner && communityContext?.community.id == target.id
      && communityContext?.membershipIsConfirmed == true
      && communityContext?.community.membershipStatus == .member
      && communitySource?.communityPublishingAvailable == true
  }
  var communityMediaHelp: String {
    switch mediaPolicy.maximumCommunityPhotoVideoAttachmentCount {
    case 2:
      String(
        localized:
          "Post text alone, or add one photo together with one video. Other attachments and polls are not supported in communities."
      )
    case 4:
      String(
        localized:
          "Post text alone, or add one to three photos together with one video. Other attachments and polls are not supported in communities."
      )
    default:
      String(
        localized:
          "Community posts support text only. Existing media or a poll must be removed before selecting a community."
      )
    }
  }
  /// Selection never discards an attachment, poll, or uncertain publication. A community the
  /// joined directory already shows as joined lets posting start at once; its header (rules,
  /// current membership) is read beside the editor instead of ahead of the Post button.
  @discardableResult public func selectDestination(
    _ selected: DraftTarget, joined: CommunitySummary? = nil
  ) async -> Bool {
    guard canChangeDestination,
      selected == .newPost || selected.communityDestination?.isValid == true,
      selected == .newPost || (poll == nil && mediaPolicy.permits(attachments, target: selected))
    else { return false }
    do { try await drafts.validateOwner(owner) } catch { return false }
    guard canChangeDestination else { return false }
    editableTarget = selected
    communityContext = nil
    communityReadFailed = false
    communityTicket = UUID()
    edited = true
    if let joined, joined.id == selected.communityDestination?.id,
      joined.membershipStatus == .member
    {
      communityContext = CommunityPostingContext(
        owner: owner, community: joined, membershipIsConfirmed: true)
      Task { await refreshCommunity() }
    } else {
      await refreshCommunity()
    }
    return true
  }
  /// Display is refreshed on selection/reopen. The publisher checks again before claiming a write.
  public func refreshCommunityIfNeeded() async {
    guard !Task.isCancelled, let target = target.communityDestination else { return }
    if let read = automaticCommunityRead {
      await read.task.value
      return
    }
    guard !checkingCommunity,
      communityReadFailed || communityContext?.owner != owner
        || communityContext?.community.id != target.id
        || communityContext?.membershipIsConfirmed != true
    else { return }
    let id = UUID()
    let task = Task {
      guard !Task.isCancelled, automaticCommunityRead?.id == id else { return }
      await refreshCommunity()
    }
    automaticCommunityRead = (id, task)
    await task.value
    if automaticCommunityRead?.id == id { automaticCommunityRead = nil }
  }
  public func refreshCommunity() async {
    guard let target = target.communityDestination else { return }
    let ticket = UUID()
    communityTicket = ticket
    // A known joined community stays usable while its header is read again.
    let known =
      communityContext.map {
        $0.owner == owner && $0.community.id == target.id && $0.membershipIsConfirmed
      } == true
    checkingCommunity = !known
    communityReadFailed = false
    if !known { communityContext = nil }
    defer { if communityTicket == ticket { checkingCommunity = false } }
    do {
      guard let communitySource else { throw CommunityPostingError.unavailable }
      let fresh = try await communitySource.readCommunity(target.id, owner: owner)
      try await drafts.validateOwner(owner)
      guard communityTicket == ticket, self.target.communityDestination == target,
        !Task.isCancelled,
        fresh.owner == owner, fresh.community.id == target.id
      else { return }
      communityContext = fresh
    } catch {
      guard communityTicket == ticket, !Task.isCancelled, !known else { return }
      communityContext = nil
      communityReadFailed = true
    }
  }

  /// Characters left under X's counting rules; negative when the text is too long. A Post
  /// Video draft submits its source address with the text, so that link counts too.
  public var remaining: Int {
    publicationPlan.remainingCharacters
  }

  public var hasMixedAnimatedAttachments: Bool {
    PublicationPlan.hasMixedAnimatedAttachments(
      attachments, target: target, mediaPolicy: mediaPolicy)
  }

  public var mediaPolicy: PostMediaPolicy {
    isThreadItem ? threadMediaPolicy : (publishing?.mediaPolicy ?? .ordinary)
  }

  /// A complete refusal leaves nothing on X, so the editor continues from the stored draft.
  /// Every other publishing or confirming phase may still hold a post and keeps the lock.
  public var outcomeIsUnknown: Bool {
    guard let publication else { return false }
    if !publication.refusalCodes.isEmpty { return false }
    return switch publication.phase {
    case .publishing, .verifying, .failed(.publishing), .failed(.verifying), .needsVerification:
      true
    default: false
    }
  }

  public var mediaIntentLocked: Bool {
    if movingToX || draft.unsent?.locksSending == true || draft.unsent?.auxiliary == true
      || draft.unsent?.phase == .confirmed
    {
      return true
    }
    // X has the post and the editor is closing; its controls stay as they were while posting.
    if case .posted = postState, !edited { return true }
    guard let publication, publication.requiresIntentConfirmation else { return false }
    return outcomeIsUnknown
  }

  public var canConfirmPostedPost: Bool {
    guard publishingAvailable, !checkingPublication, !importing else { return false }
    if case .needsVerification = postState { return true }
    return false
  }

  public var hasUnsupportedAttachments: Bool {
    if isCommunityDraft, !mediaPolicy.permits(attachments, target: target) { return true }
    if hasMixedAnimatedAttachments {
      return true
    }
    let purpose = UploadPurpose.post
    return attachments.contains { uploads.category($0, purpose) == nil }
  }

  /// Text with photos or one GIF. Unsupported or mixed animated attachments keep the draft
  /// from being posted, as does an attachment still being imported.
  public var canPost: Bool {
    canPost(using: publicationPlan)
  }

  func canPost(
    using plan: @autoclosure () -> PublicationPlan?, allowActivePosting: Bool = false
  ) -> Bool {
    if case .posted = postState { return false }
    if case .confirmedEarlier = postState { return false }
    if case .needsVerification = postState { return false }
    return !hasMarkedText && scheduleDate == nil && publishingAvailable && communityCanPost
      && (allowActivePosting || (postState != .posting && !immediateSendPending))
      && !mediaIntentLocked && !handedOffToThread
      && !outcomeIsUnknown
      && !checkingPublication && saveState != .saving && !importing && !selectingAttachments
      && !editingMedia
      && plan()?.isValidForPublish == true
      && !hasUnsupportedAttachments
      && !hasUnsupportedPoll
      && !hasUnsupportedMediaIntents
  }

  public var unsentCandidate: Draft {
    var value = draft
    value.text = text
    value.target = target
    value.attachments = attachments
    value.poll = poll
    value.options = options
    value.videoSource = videoSource
    return value
  }
  public var primaryAction: ComposerPrimaryAction {
    scheduleDate.map(ComposerPrimaryAction.schedule) ?? .post
  }
  public var offersScheduling: Bool { !isThreadItem && target == .newPost }
  public func setScheduling(_ enabled: Bool, now: Date = .now) {
    guard !mediaIntentLocked, !handedOffToThread, !sendDelay.locksEditing, postState != .posting,
      saveState != .saving, !checkingPublication
    else { return }
    guard !enabled || offersScheduling else { return }
    if enabled {
      if scheduleDate == nil { scheduleDate = now.addingTimeInterval(3600) }
    } else {
      scheduleDate = nil
    }
  }
  public func setScheduleDate(_ date: Date) {
    guard scheduleDate != nil, !mediaIntentLocked, !handedOffToThread, !sendDelay.locksEditing,
      saveState != .saving, postState != .posting
    else { return }
    scheduleDate = date
  }
  public func canSchedule(now: Date = .now) -> Bool {
    canSchedule(now: now, remainingCharacters: remaining)
  }

  func canSchedule(now: Date, remainingCharacters: @autoclosure () -> Int?) -> Bool {
    guard !hasMarkedText, let scheduleDate, canSave, postState != .posting,
      let remaining = remainingCharacters(),
      remaining >= 0,
      !sendDelay.locksEditing,
      UnsentEligibility.local(unsentCandidate, scheduled: true) == .supported,
      (try? ScheduleTime.seconds(scheduleDate, now: now)) != nil
    else { return false }
    return true
  }
  func hasUnsavedDifferences(from reference: Draft) -> Bool {
    ComposerSendIntent(self) != ComposerSendIntent(reference, owner: owner, text: reference.text)
  }

  func recordObservedRevision(_ revision: UUID?) {
    guard let revision, !observedDraftRevisions.contains(revision) else { return }
    observedDraftRevisions.append(revision)
  }

  func isEarlierRevision(_ candidate: UUID, than current: UUID) -> Bool {
    guard candidate != current,
      let candidateIndex = observedDraftRevisions.firstIndex(of: candidate),
      let currentIndex = observedDraftRevisions.firstIndex(of: current)
    else { return false }
    return candidateIndex < currentIndex
  }

  @discardableResult
  public func applyUnsent(_ snapshot: UnsentTaskSnapshot) -> Bool {
    guard snapshot.draft.id == draft.id, snapshot.draft.owner == owner.id else { return false }
    if let receipt = snapshot.receipt, receipt.owner != owner { return false }
    // Another window may act on the same draft ID while this editor holds unsaved changes.
    // Never overwrite or dismiss local edits; keep them intact and surface a conflict.
    // A confirmed move has already dropped the draft's attachments and options from this device,
    // so only what it keeps can tell this editor's content apart from the one that was moved.
    let confirmed = snapshot.outcome == .confirmed
    let differs =
      confirmed
      ? text != snapshot.draft.text || target != snapshot.draft.target
      : hasUnsavedDifferences(from: snapshot.draft)
    if edited || differs {
      saveState = .conflict
      return false
    }
    draft = snapshot.draft
    recordObservedRevision(draft.revision)
    // The editor is closing: it keeps showing the post as it was moved.
    if confirmed { return true }
    editableText = draft.text
    editableTarget = draft.target
    attachments = draft.attachments
    poll = draft.poll
    options = draft.options
    videoSource = draft.videoSource
    edited = false
    return true
  }
  @discardableResult
  public func moveToX(using model: UnsentPostsModel, at date: Date?) async -> Bool {
    guard !hasMarkedText, model.owner == owner, !movingToX,
      date.map({ (try? ScheduleTime.seconds($0, now: .now)) != nil }) ?? true,
      UnsentEligibility.local(unsentCandidate, scheduled: date != nil) == .supported,
      await save(), !edited, !hasMarkedText
    else { return false }
    movingToX = true
    defer { movingToX = false }
    guard let snapshot = await model.move(draft, at: date) else { return false }
    _ = applyUnsent(snapshot)
    return snapshot.outcome == .confirmed
  }

  /// Saves the draft, then asks X to post it; true once X confirmed the post.
  @discardableResult
  public func post() async -> Bool {
    await post(confirmedIntent: nil)
  }

  @discardableResult
  func post(confirmedIntent: ComposerSendIntent?) async -> Bool {
    guard canPost, let publishing else { return false }
    let intent = confirmedIntent ?? ComposerSendIntent(self)
    guard ComposerSendIntent(self) == intent else { return false }
    let previousState = postState
    postState = .posting
    let restored: PublishTaskSnapshot?
    do { restored = try await publishing.restore(draft, owner: owner) } catch {
      Diagnostics(category: .persistence).record(
        .publicationRestoreFailed, cause: PublishFailure.classify(error))
      postState = .failed(.preparing)
      return false
    }
    if let existing = restored {
      applyPublication(existing)
      if case .completed = existing.phase { return true }
      if case .confirmedEarlier = existing.phase { return false }
      if case .needsVerification = existing.phase { return false }
      if existing.phase == .failed(.publishing), existing.dispatched,
        existing.refusalCodes.isEmpty
      {
        return false
      }
      if existing.phase.isRunning { return await waitForPublication() }
    }
    guard !Task.isCancelled, !hasMarkedText, scheduleDate == nil,
      ComposerSendIntent(self) == intent,
      canPost(using: publicationPlan, allowActivePosting: true)
    else {
      if postState == .posting { postState = previousState }
      return false
    }
    postState = .posting
    guard await save(), !Task.isCancelled, !hasMarkedText,
      ComposerSendIntent(self) == intent,
      ComposerSendIntent(draft, owner: owner, text: draft.text) == intent,
      canPost(using: publicationPlan, allowActivePosting: true)
    else {
      postState = .failed(.preparing)
      return false
    }
    do {
      applyPublication(try await publishing.start(draft, owner: owner))
      let confirmed = await waitForPublication()
      if isCommunityDraft, postState == .failed(.preparing) { await refreshCommunity() }
      return confirmed
    } catch let failure as PublishFailure {
      Diagnostics(category: .persistence).record(.publicationFailed, cause: failure.cause)
      retainProgress(failure.draft)
      postState = .failed(failure.stage)
      if isCommunityDraft, failure.stage == .preparing { await refreshCommunity() }
    } catch {
      Diagnostics(category: .persistence).record(
        .publicationFailed, cause: PublishFailure.classify(error))
      postState = .failed(.publishing)
    }
    return false
  }

  /// Retains the saved, immutable media intent and performs only a new detail check.
  @discardableResult public func confirmPostedPost() async -> Bool {
    guard canConfirmPostedPost, let publishing else { return false }
    do {
      applyPublication(try await publishing.start(draft, owner: owner))
      return await waitForPublication()
    } catch { postState = .failed(.verifying) }
    return false
  }

  /// Called by a view task: cancelling this observation never cancels the process-owned job.
  public func observePublication() async {
    guard let publishing else {
      checkingPublication = false
      return
    }
    await refreshPublication()
    for await snapshots in await publishing.updates(owner: owner) {
      guard !Task.isCancelled else { return }
      if let snapshot = snapshots.first(where: { $0.id == draft.id }) {
        applyPublication(snapshot)
      }
    }
  }

  public func refreshPublication() async {
    guard let publishing else {
      checkingPublication = false
      return
    }
    do {
      if let snapshot = try await publishing.restore(draft, owner: owner) {
        applyPublication(snapshot)
      }
    } catch {
      postState = .failed(.preparing)
    }
    checkingPublication = false
  }
}
