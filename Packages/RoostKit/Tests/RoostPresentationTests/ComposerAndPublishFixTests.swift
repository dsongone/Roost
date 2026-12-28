import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import Testing
import UniformTypeIdentifiers

@testable import RoostApplication
@testable import RoostUI

private func installTestAccount(_ owner: AccountRef, in database: PersistenceActor) async throws {
  let login = UUID()
  try await database.beginLogin(account: owner.id, contextID: login)
  try await database.installLogin(
    AccountMetadata(
      registration: AccountRegistration(id: owner.id, loginContextID: login),
      credential: CredentialRef(
        account: owner, audience: .xWeb, mode: .cookie, revision: owner.sessionGeneration),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: owner.sessionGeneration)))
  try await database.commitLogin(contextID: login)
  try await database.finishLoginCleanup(contextID: login)
}

private func writeSyntheticPNG(to file: URL, seed: Int = 1) throws {
  let context = try #require(
    unsafe CGContext(
      data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  context.setFillColor(CGColor(red: CGFloat(seed % 5) / 5, green: 0.4, blue: 0.7, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
  let image = try #require(context.makeImage())
  let destination = try #require(
    CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(destination, image, nil)
  try #require(CGImageDestinationFinalize(destination))
}

private func writeSyntheticAnimatedGIF(to file: URL) throws {
  let destination = try #require(
    CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, 2, nil))
  let gifProperties: [CFString: Any] = [
    kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
  ]
  CGImageDestinationSetProperties(destination, gifProperties as CFDictionary)
  for frame in 0..<2 {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(
      CGColor(red: frame == 0 ? 0.9 : 0.1, green: 0.3, blue: frame == 0 ? 0.2 : 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let image = try #require(context.makeImage())
    let frameProperties: [CFString: Any] = [
      kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]
    ]
    CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary)
  }
  try #require(CGImageDestinationFinalize(destination))
}

private func sampleRemoteGif(altText: String? = "Dancing cat") throws -> DraftRemoteGif {
  let sourceURL = try #require(URL(string: "https://media0.giphy.com/media/abc/giphy.gif"))
  let previewURL = try #require(URL(string: "https://media0.giphy.com/media/abc/200.gif"))
  let thumbnailURL = try #require(URL(string: "https://media0.giphy.com/media/abc/100.gif"))
  return try #require(
    DraftRemoteGif(
      provider: .giphy,
      assetID: "gif-asset-123",
      sourceURL: sourceURL,
      previewURL: previewURL,
      thumbnailURL: thumbnailURL,
      originalAltText: altText,
      width: 200,
      height: 200))
}

private actor PauseGate {
  private var waiting: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  private var released = false

  func pause() async {
    if released { return }
    await withCheckedContinuation { continuation in
      waiting = continuation
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
    }
  }

  func entered() async {
    if waiting != nil || released { return }
    await withCheckedContinuation { arrivals.append($0) }
  }

  func release() {
    released = true
    waiting?.resume()
    waiting = nil
    for arrival in arrivals { arrival.resume() }
    arrivals.removeAll()
  }
}

private actor RecordingPublishBackend:
  MediaUploadCommands, PostCreating, PhotoMetadataWriting, RemoteGifUploading, ThreadPostVerifying
{
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .intent, .threadItem] }
  private var nextMediaID = 0
  private var nextPostID = 0
  private(set) var uploadInitializations = 0
  private(set) var sourceGifUploads = 0
  private(set) var gifMetadataCalls:
    [(altText: String?, origin: UploadedGifOrigin, mediaID: String)] =
      []
  private(set) var metadataCalls:
    [(altText: String?, warning: [MediaSensitiveWarning], mediaID: String)] = []
  private(set) var createdRequests: [PostCreation] = []
  private var appendPause: PauseGate?
  private var failOnAppendNumber: Int?
  private var appendCount = 0
  private var createFailure: (any Error)?
  private var createDispatchesBeforeFailure = true

  func setAppendPause(_ gate: PauseGate?) { appendPause = gate }
  func setFailOnAppend(_ number: Int?) { failOnAppendNumber = number }
  func setCreateFailure(_ error: (any Error)?, dispatched: Bool = true) {
    createFailure = error
    createDispatchesBeforeFailure = dispatched
  }

  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  {
    uploadInitializations += 1
    nextMediaID += 1
    return "media-\(nextMediaID)"
  }

  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)?
  ) async throws {
    appendCount += 1
    if let appendPause { await appendPause.pause() }
    if let failOnAppendNumber, appendCount == failOnAppendNumber {
      throw URLError(.networkConnectionLost)
    }
  }

  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    .succeeded
  }

  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    .succeeded
  }

  func validateSourceGif(owner: AccountRef) async throws {}

  func uploadSourceGif(_ gif: DraftRemoteGif, owner: AccountRef) async throws -> String {
    sourceGifUploads += 1
    nextMediaID += 1
    return "gif-media-\(nextMediaID)"
  }

  func setAltText(_ text: String, mediaID: String, owner: AccountRef) async throws {
    metadataCalls.append((altText: text, warning: [], mediaID: mediaID))
  }

  func setMetadata(
    altText: String?, warning: [MediaSensitiveWarning], mediaID: String, owner: AccountRef
  ) async throws {
    metadataCalls.append((altText: altText, warning: warning, mediaID: mediaID))
  }

  func setGifMetadata(
    altText: String?, origin: UploadedGifOrigin, mediaID: String, owner: AccountRef
  ) async throws {
    gifMetadataCalls.append((altText: altText, origin: origin, mediaID: mediaID))
  }

  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    switch validation {
    case .intent, .intentTargets:
      return
    default:
      return
    }
  }

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    try await beforeSend()
    createdRequests.append(request)
    if let createFailure {
      if createDispatchesBeforeFailure { onDispatched() }
      throw createFailure
    }
    onDispatched()
    nextPostID += 1
    return PostIdentity(postID: "post-\(nextPostID)")
  }

  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    throw PublishingError.unavailable
  }
}

private actor ScriptedUnsentService: UnsentPostServing {
  private var draftsList: [UnsentPost] = []
  private var scheduledList: [UnsentPost] = []
  private var nextID = 1
  private(set) var writeCount = 0
  private var failWriteWith: (any Error)?
  private var dispatchBeforeFail = true

  func seed(drafts: [UnsentPost] = [], scheduled: [UnsentPost] = []) {
    draftsList = drafts
    scheduledList = scheduled
  }

  func setFailWrite(_ error: (any Error)?, dispatched: Bool = true) {
    failWriteWith = error
    dispatchBeforeFail = dispatched
  }

  func list(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost] {
    kind == .draft ? draftsList : scheduledList
  }

  func write(
    _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
    owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> String? {
    try await beforeSend()
    writeCount += 1
    if let failWriteWith {
      if dispatchBeforeFail { onDispatched() }
      throw failWriteWith
    }
    onDispatched()
    switch operation {
    case .createDraft:
      let id = "x-draft-\(nextID)"
      nextID += 1
      draftsList.append(UnsentPost(id: id, kind: .draft, content: content))
      return id
    case .editDraft(let id):
      if let index = draftsList.firstIndex(where: { $0.id == id }) {
        draftsList[index] = UnsentPost(id: id, kind: .draft, content: content)
      }
      return id
    case .createScheduled(let seconds):
      let id = "x-sched-\(nextID)"
      nextID += 1
      scheduledList.append(
        UnsentPost(
          id: id, kind: .scheduled, content: content, executeAtSeconds: seconds,
          state: .scheduled))
      return id
    case .editScheduled(let id, let seconds):
      if let index = scheduledList.firstIndex(where: { $0.id == id }) {
        scheduledList[index] = UnsentPost(
          id: id, kind: .scheduled, content: content, executeAtSeconds: seconds,
          state: .scheduled)
      }
      return id
    case .deleteDrafts(let ids):
      draftsList.removeAll { ids.contains($0.id) }
      return nil
    case .deleteScheduled(let id):
      scheduledList.removeAll { $0.id == id }
      return nil
    case .deletePublishedDraft(let id):
      draftsList.removeAll { $0.id == id }
      return nil
    case .publishDraft:
      return nil
    }
  }
}

private struct ListReadFailingDraftStore: DraftStoring {
  private actor State {
    var failNextDraftsReads = 0
    var errorToThrow: any Error = URLError(.cannotOpenFile)
    func configure(failures: Int, error: any Error) {
      failNextDraftsReads = failures
      errorToThrow = error
    }
    func consumeFailure() -> (any Error)? {
      guard failNextDraftsReads > 0 else { return nil }
      failNextDraftsReads -= 1
      return errorToThrow
    }
  }

  let base: DraftStore
  private let state = State()

  func failNextDraftsReads(_ count: Int, error: any Error = URLError(.cannotOpenFile)) async {
    await state.configure(failures: count, error: error)
  }

  func validateOwner(_ owner: AccountRef) async throws {
    try await base.validateOwner(owner)
  }

  func drafts(owner: AccountRef) async throws -> DraftBatch {
    if let error = await state.consumeFailure() {
      throw error
    }
    return try await base.drafts(owner: owner)
  }

  func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
    try await base.draft(id, owner: owner)
  }

  func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
    try await base.save(draft, owner: owner)
  }

  func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
    try await base.delete(id, revision: revision, owner: owner)
  }
}

private struct InterceptingThreadDraftStore: ThreadDraftStoring {
  private actor Hooks {
    var beforeSave: (@Sendable () async throws -> Void)?
    var afterSave: (@Sendable (ThreadDraft) async throws -> Void)?
    func set(
      beforeSave: (@Sendable () async throws -> Void)? = nil,
      afterSave: (@Sendable (ThreadDraft) async throws -> Void)? = nil
    ) {
      self.beforeSave = beforeSave
      self.afterSave = afterSave
    }
    func runBeforeSave() async throws { try await beforeSave?() }
    func runAfterSave(_ saved: ThreadDraft) async throws { try await afterSave?(saved) }
  }

  let base: ThreadDraftStore
  private let hooks = Hooks()

  func setHooks(
    beforeSave: (@Sendable () async throws -> Void)? = nil,
    afterSave: (@Sendable (ThreadDraft) async throws -> Void)? = nil
  ) async {
    await hooks.set(beforeSave: beforeSave, afterSave: afterSave)
  }

  func read(_ id: UUID, owner: AccountRef) async throws -> ThreadDraft {
    try await base.read(id, owner: owner)
  }

  func save(_ draft: ThreadDraft, owner: AccountRef) async throws -> ThreadDraft {
    try await hooks.runBeforeSave()
    let saved = try await base.save(draft, owner: owner)
    try await hooks.runAfterSave(saved)
    return saved
  }

  func save(
    _ draft: ThreadDraft, owner: AccountRef, cleaningWith attachments: any AttachmentStoring
  ) async throws -> ThreadDraft {
    try await hooks.runBeforeSave()
    let saved = try await base.save(draft, owner: owner, cleaningWith: attachments)
    try await hooks.runAfterSave(saved)
    return saved
  }

  func delete(_ draft: ThreadDraft, owner: AccountRef) async throws -> [DraftAttachment] {
    try await base.delete(draft, owner: owner)
  }
}

private func waitUntil(
  maxIterations: Int = 2_000, _ condition: @MainActor () async -> Bool
) async {
  for _ in 0..<maxIterations {
    if await condition() { return }
    await Task.yield()
  }
  Issue.record("Timed out waiting for test condition")
}

@MainActor
struct ComposerAndPublishFixTests {

  private struct Environment {
    let database: PersistenceActor
    let owner: AccountRef
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let journal: UnsentPublicationStore
    let attachments: AttachmentStore
    let root: URL

    func makeCoordinator(
      backend: RecordingPublishBackend
    ) throws -> PublishCoordinator {
      let uploader = MediaUploader(
        commands: backend, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments-photo-\(UUID().uuidString)"))
      let gifUploader = MediaUploader(
        commands: backend, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments-gif-\(UUID().uuidString)"))
      return PublishCoordinator(
        drafts: drafts,
        attachments: attachments,
        uploader: uploader,
        publisher: backend,
        category: { attachment, _ in
          attachment.contentType == "image/gif" ? "tweet_gif" : "tweet_image"
        },
        photoPreparationDirectory: root.appendingPathComponent("prep-\(UUID().uuidString)"),
        metadata: backend,
        animatedUploader: gifUploader,
        threadDrafts: threads,
        sourceGifs: backend)
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  private func makeEnvironment(userID: String = "fix-user", generation: UInt64 = 1) async throws
    -> Environment
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: userID), sessionGeneration: generation)
    try await installTestAccount(owner, in: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-fix-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return Environment(
      database: database,
      owner: owner,
      drafts: DraftStore(persistence: database),
      threads: ThreadDraftStore(persistence: database),
      journal: UnsentPublicationStore(persistence: database),
      attachments: AttachmentStore(root: root),
      root: root)
  }

  // MARK: - A02-29 & D02-59: Remote GIF warnings & ALT validation

  @Test func remoteGifDisallowsAddingWarningsAllowsRemovingLegacyAndPreservesLocalGifWarnings()
    async throws
  {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    let coordinator = try env.makeCoordinator(backend: backend)

    // 1. Remote GIF rejects adding warnings in model and marks supportsSensitiveWarnings = false.
    let gif = try sampleRemoteGif(altText: "Dancing cat")
    let model = ComposerModel(
      owner: env.owner, drafts: env.drafts, attachments: env.attachments, publishing: coordinator)
    #expect(model.attachRemoteGif(gif))
    let remoteAttachment = try #require(model.remoteGif)
    #expect(!remoteAttachment.supportsSensitiveWarnings)
    #expect(model.canPost)
    // Post options were never observed with an X GIF, so they cannot be turned on beside one…
    model.setReplyAudience(.following)
    model.setMadeWithAI(true)
    #expect(model.options.isDefault && model.replyAudienceAvailability == .unsupported)
    // …and options chosen before the GIF can be removed instead of silently blocking the post.
    let optionsFirst = ComposerModel(
      owner: env.owner, drafts: env.drafts, attachments: env.attachments, publishing: coordinator)
    optionsFirst.setReplyAudience(.following)
    #expect(optionsFirst.attachRemoteGif(gif))
    #expect(!optionsFirst.canPost && optionsFirst.canRemoveUnsupportedOptions)
    optionsFirst.removeUnsupportedOptions()
    #expect(optionsFirst.canPost && !optionsFirst.canRemoveUnsupportedOptions)
    model.setWarnings([.other], for: remoteAttachment.id)
    #expect(model.remoteGif?.sensitiveWarnings.isEmpty == true)

    // 2. Legacy saved draft with a warning on a remote GIF is blocked before upload, never writes
    //    .confirmed(warning), and allows removing the warning so publishing succeeds.
    var legacyAttachment = DraftAttachment(remoteGif: gif, altText: "Dancing cat")
    legacyAttachment.setWarnings([.other])
    let legacyDraft = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "Check", attachments: [legacyAttachment]),
      owner: env.owner)
    let plan = PublicationPlan.evaluate(
      draft: legacyDraft, isThreadItem: false, mediaPolicy: .ordinary,
      hasAnimatedUploader: true, hasVideoUploader: true)
    #expect(plan.issues.contains(.unsupportedRemoteGifWarning))
    #expect(plan.issues.contains(.invalidRemoteGif))
    #expect(!plan.isValidForPublish)

    do {
      _ = try await coordinator.publish(legacyDraft, owner: env.owner)
      Issue.record("Expected remote GIF with legacy warning to fail before upload")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .preparing)
      #expect(failure.cause == .invalidInput)
    }
    #expect(await backend.sourceGifUploads == 0)
    #expect(await backend.gifMetadataCalls.isEmpty)
    #expect(await backend.createdRequests.isEmpty)

    // Even direct writeAttachmentMetadata on a pre-uploaded remote GIF with warnings must refuse
    // and never persist .confirmed(warning).
    var tainted = legacyDraft
    tainted.attachments[0].upload = UploadedMedia(
      mediaID: "pre-1", byteCount: 0, sha256: gif.assetID, uploadedAt: Date(),
      category: "tweet_gif")
    do {
      _ = try await coordinator.writeAttachmentMetadata(
        tainted, owner: env.owner, threadRun: nil, progress: nil)
      Issue.record("Expected writeAttachmentMetadata to reject remote GIF with warning")
    } catch let failure as PublishFailure {
      #expect(failure.cause == .invalidInput)
      #expect(failure.draft.attachments[0].upload?.warning == nil)
    }
    #expect(await backend.gifMetadataCalls.isEmpty)

    // Legacy draft opened in ComposerModel can remove the warning and publish cleanly.
    let legacyModel = ComposerModel(
      owner: env.owner, draft: legacyDraft, drafts: env.drafts, attachments: env.attachments,
      publishing: coordinator)
    await legacyModel.refreshPublication()
    #expect(legacyModel.hasUnsupportedRemoteGifWarning)
    #expect(!legacyModel.canPost)
    legacyModel.setWarnings([], for: legacyAttachment.id)
    #expect(legacyModel.remoteGif?.sensitiveWarnings.isEmpty == true)
    #expect(legacyModel.canPost)
    #expect(await legacyModel.save())
    _ = try await coordinator.publish(legacyModel.draft, owner: env.owner)
    #expect(await backend.sourceGifUploads == 1)
    #expect(await backend.gifMetadataCalls.count == 1)
    #expect(await backend.createdRequests.count == 1)

    // 3. Local animated GIF still supports sensitive warnings end-to-end.
    let gifFile = env.root.appendingPathComponent("local.gif")
    try writeSyntheticAnimatedGIF(to: gifFile)
    var localGif = try env.attachments.importFile(
      from: gifFile, owner: env.owner.id, contentType: "image/gif")
    #expect(localGif.supportsSensitiveWarnings)
    localGif.setWarnings([.other])
    let localGifDraft = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "Local GIF", attachments: [localGif]),
      owner: env.owner)
    let localPlan = PublicationPlan.evaluate(
      draft: localGifDraft, isThreadItem: false, mediaPolicy: .ordinary,
      hasAnimatedUploader: true, hasVideoUploader: true)
    #expect(localPlan.isValidForPublish)
    _ = try await coordinator.publish(localGifDraft, owner: env.owner)
    let metaCalls = await backend.metadataCalls
    #expect(metaCalls.count == 1)
    #expect(metaCalls.first?.warning == [.other])
  }

  @Test func remoteGifRequiresNonEmptyAltBeforeUploadAcrossPlanModelAndCoordinator() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    let coordinator = try env.makeCoordinator(backend: backend)

    let emptyAltGif = try sampleRemoteGif(altText: nil)
    let blankAttachment = DraftAttachment(remoteGif: emptyAltGif, altText: "   ")
    let blankDraft = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "Hi", attachments: [blankAttachment]),
      owner: env.owner)

    let plan = PublicationPlan.evaluate(
      draft: blankDraft, isThreadItem: false, mediaPolicy: .ordinary,
      hasAnimatedUploader: true, hasVideoUploader: true)
    #expect(plan.issues.contains(.invalidRemoteGif))
    #expect(!plan.isValidForPublish)

    let model = ComposerModel(
      owner: env.owner, draft: blankDraft, drafts: env.drafts, attachments: env.attachments,
      publishing: coordinator)
    await model.refreshPublication()
    #expect(model.hasRemoteGifMissingAltText)
    #expect(!model.canPost)

    do {
      _ = try await coordinator.publish(blankDraft, owner: env.owner)
      Issue.record("Expected blank ALT remote GIF to fail before upload")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .preparing)
      #expect(failure.cause == .invalidInput)
    }
    #expect(await backend.sourceGifUploads == 0)
    #expect(await backend.gifMetadataCalls.isEmpty)
    #expect(await backend.createdRequests.isEmpty)

    // Providing non-empty ALT makes it valid and publishable; clearing it disables posting again.
    model.setGifAltText("Funny cat")
    #expect(!model.hasRemoteGifMissingAltText)
    #expect(model.canPost)
    model.setGifAltText("   ")
    #expect(model.hasRemoteGifMissingAltText)
    #expect(!model.canPost)
  }

  // MARK: - A02-36: PublishCoordinator.restore nil-receipt branch checks cancellation & active job

  @Test func singleRestoreWithoutReceiptRespectsCancellationAndActiveRunningJob() async throws {
    let env = try await makeEnvironment(userID: "reentry-user", generation: 1)
    defer { env.cleanup() }
    let owner2 = AccountRef(id: env.owner.id, sessionGeneration: 2)
    try await installTestAccount(owner2, in: env.database)

    let pngFile = env.root.appendingPathComponent("p.png")
    try writeSyntheticPNG(to: pngFile)
    let photo = try env.attachments.importFile(
      from: pngFile, owner: owner2.id, contentType: "image/png")
    let draft = try await env.drafts.save(
      Draft(owner: owner2.id, target: .newPost, text: "Active", attachments: [photo]),
      owner: owner2)

    let gate = PauseGate()
    let backend = RecordingPublishBackend()
    await backend.setAppendPause(gate)
    let coordinator = try env.makeCoordinator(backend: backend)

    _ = try await coordinator.start(draft, owner: owner2)
    await gate.entered()

    // Cross-owner restore must reject without clearing owner2's running job.
    await #expect(throws: PublishFailure.self) {
      _ = try await coordinator.restore(draft, owner: env.owner)
    }
    #expect(await coordinator.task(draft.id, owner: owner2)?.phase.isRunning == true)

    // Cancelled restore task must throw CancellationError without touching the active job.
    let cancelledRestore = Task {
      try await coordinator.restore(draft, owner: owner2)
    }
    cancelledRestore.cancel()
    let outcome = await cancelledRestore.result
    switch outcome {
    case .failure(is CancellationError):
      break
    case .success(let snapshot):
      // If restore hit the fast-path running check before suspension, it must still preserve job.
      #expect(snapshot?.phase.isRunning == true)
    case .failure(let error):
      Issue.record("Unexpected error: \(error)")
    }

    #expect(await coordinator.cancel(draft.id, owner: owner2))
    await gate.release()
  }

  // MARK: - C01-65 & C01-54: Stale R1 failure does not regress R2; retainProgress checks warnings

  @Test func staleFailedSnapshotForR1DoesNotRegressR2AndAllowsCleanRetry() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let pngFile = env.root.appendingPathComponent("a.png")
    try writeSyntheticPNG(to: pngFile)
    let photo = try env.attachments.importFile(
      from: pngFile, owner: env.owner.id, contentType: "image/png")
    let r1 = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "R1", attachments: [photo]),
      owner: env.owner)

    let backend = RecordingPublishBackend()
    await backend.setFailOnAppend(1)
    let coordinator = try env.makeCoordinator(backend: backend)

    let model = ComposerModel(
      owner: env.owner, draft: r1, drafts: env.drafts, attachments: env.attachments,
      publishing: coordinator)
    await model.refreshPublication()
    #expect(await model.post() == false)
    #expect(model.postState == .failed(.uploading))
    let staleFailedR1 = try #require(await coordinator.task(r1.id, owner: env.owner))

    // User edits draft and saves R2.
    model.text = "R2 updated"
    #expect(await model.save())
    let r2 = model.draft
    #expect(r2.revision != r1.revision)

    // Delivering the stale R1 failed broadcast must NOT regress model.draft back to R1.
    model.applyPublication(staleFailedR1)
    #expect(model.draft.revision == r2.revision)
    #expect(model.text == "R2 updated")

    // Reopening on R2 clears the superseded R1 failure job in PublishCoordinator and publishes R2.
    await backend.setFailOnAppend(nil)
    let reopened = ComposerModel(
      owner: env.owner, draft: r2, drafts: env.drafts, attachments: env.attachments,
      publishing: coordinator)
    await reopened.refreshPublication()
    #expect(reopened.draft.revision == r2.revision)
    #expect(reopened.publication == nil)
    #expect(await coordinator.task(r2.id, owner: env.owner) == nil)
    #expect(await reopened.post())
    #expect(await backend.createdRequests.count == 1)
  }

  @Test func retainProgressChecksSensitiveWarningsBeforeCopyingUploadReceipt() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let pngFile = env.root.appendingPathComponent("warn.png")
    try writeSyntheticPNG(to: pngFile)
    var photo = try env.attachments.importFile(
      from: pngFile, owner: env.owner.id, contentType: "image/png")
    let receipt = UploadedMedia(
      mediaID: "uploaded-1", byteCount: photo.byteCount ?? 10, sha256: "abc",
      uploadedAt: Date(), category: "tweet_image", warning: nil)
    photo.upload = receipt
    let savedR1 = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "With photo", attachments: [photo]),
      owner: env.owner)

    let failedSnapshot = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: env.owner, draft: savedR1,
      phase: .failed(.uploading), completedAttachments: 1, totalAttachments: 1,
      upload: nil, stopping: false)

    let model = ComposerModel(
      owner: env.owner, draft: savedR1, drafts: env.drafts, attachments: env.attachments)
    model.applyPublication(failedSnapshot)
    #expect(model.attachments[0].upload == receipt)

    // Changing warnings clears upload; replaying the stale snapshot must NOT restore old upload.
    model.setWarnings([.other], for: photo.id)
    #expect(model.attachments[0].upload == nil)
    model.applyPublication(failedSnapshot)
    #expect(model.attachments[0].sensitiveWarnings == [.other])
    #expect(model.attachments[0].upload == nil)

    // Saving must now succeed without hitting PersistenceError.corruptRecord.
    #expect(await model.save())

    // Contrast: unchanged warnings still reuse the receipt from retainProgress.
    var noUploadDraft = savedR1
    noUploadDraft.attachments[0].upload = nil
    let unchangedModel = ComposerModel(
      owner: env.owner, draft: noUploadDraft, drafts: env.drafts, attachments: env.attachments)
    unchangedModel.retainProgress(savedR1)
    #expect(unchangedModel.attachments[0].upload == receipt)
  }

  // MARK: - C01-55 & C01-53: Confirmed send intent lock & options/videoSource dirty tracking

  @Test func confirmedSendIntentRejectsPostConfirmationEditsAndLocksTextDuringSend() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let saved = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "first"), owner: env.owner)
    let backend = RecordingPublishBackend()
    let coordinator = try env.makeCoordinator(backend: backend)

    let model = ComposerModel(
      owner: env.owner, draft: saved, drafts: env.drafts, attachments: env.attachments,
      publishing: coordinator)
    await model.refreshPublication()

    // 1. Freeze intent, edit text or options afterward -> post(confirmedIntent:) aborts with 0 creates.
    let frozenFirst = ComposerSendIntent(model)
    model.text = "edited"
    #expect(await model.post(confirmedIntent: frozenFirst) == false)
    #expect(await backend.createdRequests.isEmpty)

    model.text = "first"
    let frozenBeforeOption = ComposerSendIntent(model)
    model.setPaidPartnership(true)
    #expect(await model.post(confirmedIntent: frozenBeforeOption) == false)
    #expect(await backend.createdRequests.isEmpty)

    // 2. While save/post is in flight, text setter rejects mutations so edited text cannot sneak in.
    model.setPaidPartnership(false)
    let saveGate = PauseGate()
    let lockedModel = ComposerModel(
      owner: env.owner, draft: saved, drafts: env.drafts, attachments: env.attachments,
      publishing: coordinator,
      saveDraft: { draft in
        await saveGate.pause()
        return try await env.drafts.save(draft, owner: env.owner)
      })
    await lockedModel.refreshPublication()
    let sendTask = Task { await lockedModel.post() }
    await saveGate.entered()
    #expect(lockedModel.postState == .posting)
    lockedModel.text = "sneaky edit"
    lockedModel.setMadeWithAI(true)
    #expect(lockedModel.text == "first")
    #expect(!lockedModel.options.madeWithAI)
    await saveGate.release()
    #expect(await sendTask.value)
    let created = await backend.createdRequests
    #expect(created.count == 1)

    // 3. Once X confirmed the post the editor is closing: its controls stay locked, so a tap on
    // the way out changes nothing.
    guard case .posted = lockedModel.postState else {
      Issue.record("Expected a confirmed post")
      return
    }
    lockedModel.setMadeWithAI(true)
    #expect(!lockedModel.options.madeWithAI)
    #expect(!lockedModel.canEditPoll)
    #expect(!lockedModel.canChangeDestination)
    #expect(!lockedModel.edited)
    if case .standard(let text, _, _, let options) = created.first {
      #expect(text == "first")
      #expect(options == .default)
    } else {
      Issue.record("Expected standard post creation")
    }
  }

  @Test func externalCompletionKeepsEditedTrueWhenOnlyOptionsOrVideoSourceChanged() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let videoSource = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "999"), author: UserIdentity(userID: "author-1"),
        username: "author"))
    let saved = try await env.drafts.save(
      Draft(
        owner: env.owner.id, target: .newPost, text: "Check video", videoSource: videoSource),
      owner: env.owner)

    let completed = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: UUID(), owner: env.owner, draft: saved,
      phase: .completed(PostIdentity(postID: "posted-1")), completedAttachments: 0,
      totalAttachments: 0, upload: nil, stopping: false)
    let earlier = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: UUID(), owner: env.owner, draft: saved,
      phase: .confirmedEarlier(PostIdentity(postID: "posted-1")), completedAttachments: 0,
      totalAttachments: 0, upload: nil, stopping: false)

    // Editing only paidPartnership keeps edited == true on both .completed and .confirmedEarlier.
    let plainSaved = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "Plain"), owner: env.owner)
    let plainCompleted = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: UUID(), owner: env.owner, draft: plainSaved,
      phase: .completed(PostIdentity(postID: "posted-2")), completedAttachments: 0,
      totalAttachments: 0, upload: nil, stopping: false)
    let optionsModel = ComposerModel(
      owner: env.owner, draft: plainSaved, drafts: env.drafts, attachments: env.attachments)
    optionsModel.setPaidPartnership(true)
    #expect(optionsModel.edited)
    optionsModel.applyPublication(plainCompleted)
    #expect(optionsModel.edited)

    // Removing only videoSource keeps edited == true on both .completed and .confirmedEarlier.
    let videoModel = ComposerModel(
      owner: env.owner, draft: saved, drafts: env.drafts, attachments: env.attachments)
    videoModel.removeVideoSource()
    #expect(videoModel.edited)
    videoModel.applyPublication(completed)
    #expect(videoModel.edited)
    videoModel.applyPublication(earlier)
    #expect(videoModel.edited)

    // Unedited window clears edited == false cleanly.
    let cleanModel = ComposerModel(
      owner: env.owner, draft: saved, drafts: env.drafts, attachments: env.attachments)
    cleanModel.applyPublication(completed)
    #expect(!cleanModel.edited)
  }

  // MARK: - C02-01, C02-02, C02-07: UnsentPostsModel & multi-window unsent protection

  @Test func unsentSaveDoesNotReuseUnrelatedLockedCopyAForNewlyTypedTextB() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    let publisher = try env.makeCoordinator(backend: backend)
    let service = ScriptedUnsentService()
    let existingPost = UnsentPost(
      id: "remote-1", kind: .draft, content: .text("Remote original"),
      authorID: env.owner.id.userID)
    await service.seed(drafts: [existingPost])
    let coordinator = UnsentCoordinator(
      service: service, drafts: env.drafts, journal: env.journal,
      attachments: env.attachments, publisher: publisher)
    let model = UnsentPostsModel(
      owner: env.owner, coordinator: coordinator, drafts: env.drafts,
      journal: env.journal, publisher: publisher)

    // Create a locked pending auxiliary createDraft A.
    let draftA = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "Text A"), owner: env.owner)
    var receiptA = UnsentPublication(
      owner: env.owner, draftID: draftA.id, operation: .createDraft,
      content: .text("Text A"), baselineIDs: [], auxiliary: true)
    receiptA.phase = .unknown
    receiptA.dispatched = true
    let lockedA = try await env.journal.begin(receiptA, draft: draftA, owner: env.owner)
    #expect(lockedA.unsent?.locksSending == true)

    // Saving local copy B must NOT return locked A; B is saved separately and A's lock stays.
    let savedB = try #require(
      await model.saveLocalCopy(
        content: .text("Text B"), source: nil, kind: .draft, date: Date().addingTimeInterval(3600)))
    #expect(savedB.id != lockedA.id)
    #expect(savedB.unsent?.content == .text("Text B"))
    let allDrafts = try await env.drafts.drafts(owner: env.owner).drafts
    let refreshedA = try #require(allDrafts.first { $0.id == lockedA.id })
    #expect(refreshedA.unsent?.locksSending == true)
    #expect(allDrafts.contains { $0.id == savedB.id && $0.text == "Text B" })

    // Trying to saveLocalCopy passing locked A directly must fail rather than reporting saved.
    let rejectedDirect = await model.saveLocalCopy(
      content: .text("Text C"), source: nil, kind: .draft, date: Date().addingTimeInterval(3600),
      existing: lockedA)
    #expect(rejectedDirect == nil)
    #expect(model.localCopyResult?.saved == false)

    // Create a locked editDraft A targeting existingPost.id.
    let editRowA = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "Edit A"), owner: env.owner)
    var editReceiptA = UnsentPublication(
      owner: env.owner, draftID: editRowA.id, operation: .editDraft(existingPost.id),
      content: .text("Edit A"), baselineIDs: nil, auxiliary: true, targets: [existingPost])
    editReceiptA.phase = .unknown
    editReceiptA.dispatched = true
    _ = try await env.journal.begin(editReceiptA, draft: editRowA, owner: env.owner)

    // Sending DIFFERENT edit B to the same existingPost must reject (preserving A's lock, 0 writes).
    let rejectedEdit = await model.save(content: .text("Edit B"), source: existingPost, at: nil)
    #expect(rejectedEdit == nil)
    #expect(model.actionFailed)
    #expect(await service.writeCount == 0)

    // Saving a local copy of edit B while edit A locks the same remote draft rejects cleanly
    // (preserving A's lock, staying on B without reporting saved: true, and creating no orphan).
    let localEditB = await model.saveLocalCopy(
      content: .text("Edit B"), source: existingPost, kind: .draft,
      date: Date().addingTimeInterval(3600))
    #expect(localEditB == nil)
    #expect(model.localCopyResult?.saved == false)
    let afterEditReject = try await env.drafts.drafts(owner: env.owner).drafts
    #expect(afterEditReject.first { $0.id == editRowA.id }?.unsent?.locksSending == true)
    #expect(!afterEditReject.contains { $0.text == "Edit B" && $0.unsent == nil })

    // Retrying the exact same edit attempt A reconciles A rather than creating a duplicate write.
    await service.seed(drafts: [
      UnsentPost(
        id: existingPost.id, kind: .draft, content: .text("Edit A"),
        authorID: env.owner.id.userID)
    ])
    let reconciledA = await model.save(content: .text("Edit A"), source: existingPost, at: nil)
    #expect(reconciledA?.id == editRowA.id)
    #expect(reconciledA?.outcome == .confirmed)
    #expect(await service.writeCount == 0)
  }

  @Test func postConfirmationLocalCopyReadFailureKeepsConfirmedOutcomeWithoutActionFailed()
    async throws
  {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    let publisher = try env.makeCoordinator(backend: backend)
    let service = ScriptedUnsentService()
    let coordinator = UnsentCoordinator(
      service: service, drafts: env.drafts, journal: env.journal,
      attachments: env.attachments, publisher: publisher)
    let flakyDrafts = ListReadFailingDraftStore(base: env.drafts)
    let model = UnsentPostsModel(
      owner: env.owner, coordinator: coordinator, drafts: flakyDrafts,
      journal: env.journal, publisher: publisher)

    // Loaded state: load once, then fail ONLY the post-confirmation localCopies read.
    await model.load()
    #expect(model.loaded)
    // First drafts() read inside save() is findRetainedAuxiliary; second is loadLocalCopies in install().
    // Save with an existing unlocked local copy so findRetainedAuxiliary is skipped and the very
    // next drafts() call is install()'s loadLocalCopies!
    let existingCopy = try #require(
      await model.saveLocalCopy(
        content: .text("Confirmed draft"), source: nil, kind: .draft,
        date: Date().addingTimeInterval(3600)))
    await flakyDrafts.failNextDraftsReads(1)

    let result = await model.save(
      content: .text("Confirmed draft"), source: nil, at: nil, local: existingCopy)
    #expect(result?.outcome == .confirmed)
    #expect(!model.actionFailed)
    #expect(model.failed)
    #expect(await service.writeCount == 1)
    #expect(model.xDrafts.count == 1)
    #expect(model.last?.outcome == .confirmed)
    #expect(model.localCopies.isEmpty)

    // Unloaded state with same-session localCopies read failure also preserves .confirmed outcome.
    let unloadedModel = UnsentPostsModel(
      owner: env.owner, coordinator: coordinator, drafts: flakyDrafts,
      journal: env.journal, publisher: publisher)
    let secondCopy = try #require(
      await model.saveLocalCopy(
        content: .text("Second confirmed"), source: nil, kind: .draft,
        date: Date().addingTimeInterval(3600)))
    await flakyDrafts.failNextDraftsReads(1)
    let unloadedResult = await unloadedModel.save(
      content: .text("Second confirmed"), source: nil, at: nil, local: secondCopy)
    #expect(unloadedResult?.outcome == .confirmed)
    #expect(!unloadedModel.actionFailed)
    #expect(unloadedModel.failed)
    #expect(await service.writeCount == 2)

    // Superseded session errors during post-confirmation read are NOT swallowed.
    let thirdCopy = try #require(
      await model.saveLocalCopy(
        content: .text("Third draft"), source: nil, kind: .draft,
        date: Date().addingTimeInterval(3600)))
    await flakyDrafts.failNextDraftsReads(1, error: DraftError.superseded)
    let supersededResult = await model.save(
      content: .text("Third draft"), source: nil, at: nil, local: thirdCopy)
    #expect(supersededResult == nil)
    #expect(model.actionFailed)
  }

  @Test func externalUnsentResultDoesNotWipeUnsavedEditsInAnotherWindow() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let saved = try await env.drafts.save(
      Draft(owner: env.owner.id, target: .newPost, text: "Original text"), owner: env.owner)
    let confirmed = UnsentTaskSnapshot(
      draft: saved,
      receipt: UnsentPublication(
        owner: env.owner, draftID: saved.id, operation: .createDraft,
        content: .text("Original text"), baselineIDs: []),
      outcome: .confirmed, dispatched: true)

    // Window B holds unsaved edits on the same draft ID -> must NOT overwrite or clear edited.
    let windowB = ComposerModel(
      owner: env.owner, draft: saved, drafts: env.drafts, attachments: env.attachments)
    windowB.text = "Window B unsaved edit"
    #expect(windowB.edited)
    #expect(windowB.applyUnsent(confirmed) == false)
    #expect(windowB.text == "Window B unsaved edit")
    #expect(windowB.edited)
    #expect(windowB.saveState == .conflict)
    // Window B can save its preserved edits as a new draft.
    #expect(await windowB.saveCopyAsNewDraft())
    #expect(windowB.draft.id != saved.id)
    #expect(windowB.draft.text == "Window B unsaved edit")

    // Window C has no local changes -> applies cleanly and allows dismiss.
    let windowC = ComposerModel(
      owner: env.owner, draft: saved, drafts: env.drafts, attachments: env.attachments)
    #expect(windowC.applyUnsent(confirmed))
    #expect(!windowC.edited)

    // The confirmed draft comes back without the photos and options cleanup removed: the editor
    // that moved it closes instead of reporting a change made elsewhere.
    var withOptions = Draft(owner: env.owner.id, target: .newPost, text: "Scheduled text")
    withOptions.options.madeWithAI = true
    withOptions.attachments = [
      DraftAttachment(relativePath: "photo.jpg", contentType: "image/jpeg", byteCount: 3)
    ]
    let windowD = ComposerModel(
      owner: env.owner, draft: withOptions, drafts: env.drafts, attachments: env.attachments)
    var cleaned = Draft(
      id: withOptions.id, owner: env.owner.id, target: .newPost, text: "Scheduled text")
    var receipt = UnsentPublication(
      owner: env.owner, draftID: withOptions.id, operation: .createScheduled(1),
      content: .text("Scheduled text"), baselineIDs: [])
    receipt.phase = .confirmed
    cleaned.unsent = receipt
    #expect(
      windowD.applyUnsent(
        UnsentTaskSnapshot(
          draft: cleaned, receipt: receipt, outcome: .confirmed, dispatched: true)))
    #expect(windowD.saveState != .conflict)
    #expect(windowD.attachments.count == 1)
    #expect(windowD.mediaIntentLocked)

    // Different account is ignored without conflict.
    let otherOwner = AccountRef(id: AccountID(userID: "other-user"), sessionGeneration: 1)
    let otherModel = ComposerModel(
      owner: otherOwner,
      draft: Draft(id: saved.id, owner: otherOwner.id, target: .newPost, text: "Other"),
      drafts: env.drafts, attachments: env.attachments)
    #expect(otherModel.applyUnsent(confirmed) == false)
    #expect(otherModel.saveState == .idle)

    // UnsentEditorExternalUpdate protects unsaved edits in auxiliary editor windows too.
    let preserve = UnsentEditorExternalUpdate.resolve(
      result: confirmed, editorOwner: env.owner, localID: saved.id,
      hasUnsavedChanges: true, currentContent: .text("Edited locally"),
      kind: .draft, currentDate: Date())
    #expect(preserve == .preserveLocalEdits(detachLocalCopy: true))

    let cleanApply = UnsentEditorExternalUpdate.resolve(
      result: confirmed, editorOwner: env.owner, localID: saved.id,
      hasUnsavedChanges: false, currentContent: .text("Original text"),
      kind: .draft, currentDate: Date())
    #expect(cleanApply == .apply(dismiss: true))
  }

  // MARK: - C02-10, C02-53, C02-54, C02-09, C02-13, C02-08: Thread composer fixes

  @Test func emptyingSavedNonEmptyThreadRequiresCloseConfirmationWhileNewEmptyThreadAutoDiscards()
    async throws
  {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    let publish = try env.makeCoordinator(backend: backend)
    let threadCoordinator = ThreadPublishCoordinator(
      threads: env.threads, drafts: env.drafts, publishing: publish, verifier: backend)

    // 1. Brand-new blank thread auto-discards without confirmation.
    let blankModel = ThreadComposerModel(
      owner: env.owner, threads: env.threads, drafts: env.drafts, attachments: env.attachments,
      coordinator: threadCoordinator, publishingAvailable: true)
    await blankModel.reload()
    #expect(blankModel.savedIsEmpty)
    #expect(!blankModel.needsCloseConfirmation)
    #expect(await blankModel.finishEditing())
    #expect(blankModel.deleted)

    // 2. Previously saved non-empty thread emptied to whitespace keeps needsCloseConfirmation == true
    //    and never auto-deletes.
    let savedThread = try await env.threads.save(
      ThreadDraft(
        owner: env.owner.id,
        items: [
          Draft(owner: env.owner.id, target: .newPost, text: "First"),
          Draft(owner: env.owner.id, target: .newPost, text: "Second"),
        ]),
      owner: env.owner)
    let model = ThreadComposerModel(
      owner: env.owner, group: savedThread, threads: env.threads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)
    await model.reload()
    model.setText("", for: savedThread.items[0].id)
    model.setText("   \n ", for: savedThread.items[1].id)
    #expect(model.isEmpty)
    #expect(!model.savedIsEmpty)
    #expect(model.needsCloseConfirmation)
    #expect(await model.finishEditing() == false)
    await model.discardEmptyDraft()
    #expect(!model.deleted)

    // Discarding changes restores saved content and preserves the thread in storage.
    #expect(await model.discardOnClose())
    #expect(!model.deleted)
    let stillStored = try await env.threads.read(savedThread.id, owner: env.owner)
    #expect(stillStored.items.map(\.text) == ["First", "Second"])
  }

  @Test func externalThreadRevisionTriggersConflictOnSamePartAndMergesDifferentParts()
    async throws
  {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    let publish = try env.makeCoordinator(backend: backend)
    let threadCoordinator = ThreadPublishCoordinator(
      threads: env.threads, drafts: env.drafts, publishing: publish, verifier: backend)

    let r1 = try await env.threads.save(
      ThreadDraft(
        owner: env.owner.id,
        items: [
          Draft(owner: env.owner.id, target: .newPost, text: "Part 1"),
          Draft(owner: env.owner.id, target: .newPost, text: "Part 2"),
        ]),
      owner: env.owner)
    let p1 = r1.items[0].id
    let p2 = r1.items[1].id

    let windowA = ThreadComposerModel(
      owner: env.owner, group: r1, threads: env.threads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)
    let windowB = ThreadComposerModel(
      owner: env.owner, group: r1, threads: env.threads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)
    await windowA.reload()
    let observeB = Task { await windowB.observe() }
    defer { observeB.cancel() }
    await waitUntil { windowB.group.revision == r1.revision }

    // 1. Different part edited in Window A merges cleanly with Window B's edit on Part 1.
    windowB.setText("Part 1 from B", for: p1)
    windowA.setText("Part 2 from A", for: p2)
    #expect(await windowA.saveTextChanges())
    await waitUntil { windowB.text(for: p2) == "Part 2 from A" }
    #expect(!windowB.conflict)
    #expect(windowB.text(for: p1) == "Part 1 from B")
    #expect(await windowB.saveTextChanges())
    let merged = try await env.threads.read(r1.id, owner: env.owner)
    #expect(merged.items.map(\.text) == ["Part 1 from B", "Part 2 from A"])

    // Sync Window A to the merged revision before testing same-part conflict.
    await windowA.reload()

    // 2. Same part edited in both windows triggers conflict protection in Window B.
    let baseRev = windowB.group.revision
    windowB.setText("Part 1 conflict B", for: p1)
    windowA.setText("Part 1 saved by A", for: p1)
    #expect(await windowA.saveTextChanges())
    await waitUntil { windowB.conflict }
    #expect(windowB.failed)
    #expect(windowB.group.revision == baseRev)
    #expect(windowB.text(for: p1) == "Part 1 conflict B")
    #expect(!windowB.canPublish)
    #expect(await windowB.saveTextChanges() == false)

    // Database still holds Window A's saved text; Window B can save its edits as a new thread.
    let storedOriginal = try await env.threads.read(r1.id, owner: env.owner)
    #expect(storedOriginal.items[0].text == "Part 1 saved by A")
    let savedCopy = try #require(await windowB.saveCopyAsNewThread())
    #expect(savedCopy.id != r1.id)
    #expect(savedCopy.items[0].text == "Part 1 conflict B")
  }

  @Test func frozenDeleteThreadTargetRefusesNewerRevisionR2() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    let publish = try env.makeCoordinator(backend: backend)
    let threadCoordinator = ThreadPublishCoordinator(
      threads: env.threads, drafts: env.drafts, publishing: publish, verifier: backend)

    let r1 = try await env.threads.save(
      ThreadDraft(
        owner: env.owner.id,
        items: [
          Draft(owner: env.owner.id, target: .newPost, text: "One"),
          Draft(owner: env.owner.id, target: .newPost, text: "Two"),
        ]),
      owner: env.owner)

    let windowA = ThreadComposerModel(
      owner: env.owner, group: r1, threads: env.threads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)
    let windowB = ThreadComposerModel(
      owner: env.owner, group: r1, threads: env.threads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)
    let observeA = Task { await windowA.observe() }
    defer { observeA.cancel() }
    await waitUntil { windowA.group.revision == r1.revision }
    await windowB.reload()

    // Window A opens the delete confirmation dialog and freezes R1.
    let frozenR1 = windowA.group

    // Window B edits and saves R2; Window A receives R2 via observe().
    windowB.setText("Two with new content", for: r1.items[1].id)
    #expect(await windowB.saveTextChanges())
    await waitUntil { windowA.group.revision == windowB.group.revision }

    // Confirming the stale R1 delete dialog must NOT delete R2.
    await windowA.deleteLocalDraft(expected: frozenR1)
    #expect(!windowA.deleted)
    #expect(windowA.conflict)
    let stillPresent = try await env.threads.read(r1.id, owner: env.owner)
    #expect(stillPresent.items[1].text == "Two with new content")
  }

  @Test func frozenUncertainAcknowledgementCannotUnlockNewerAttemptB() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let backend = RecordingPublishBackend()
    await backend.setCreateFailure(URLError(.timedOut), dispatched: true)
    let publish = try env.makeCoordinator(backend: backend)
    let threadCoordinator = ThreadPublishCoordinator(
      threads: env.threads, drafts: env.drafts, publishing: publish, verifier: backend)

    let saved = try await env.threads.save(
      ThreadDraft(
        owner: env.owner.id,
        items: [
          Draft(owner: env.owner.id, target: .newPost, text: "Part 1"),
          Draft(owner: env.owner.id, target: .newPost, text: "Part 2"),
        ]),
      owner: env.owner)

    let model = ThreadComposerModel(
      owner: env.owner, group: saved, threads: env.threads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)
    let observeTask = Task { await model.observe() }
    defer { observeTask.cancel() }
    await waitUntil { model.group.revision == saved.revision }

    // Attempt A ends uncertain; freeze confirmation for A when alert opens.
    await model.start()
    await waitUntil { model.pendingUncertainAcknowledgement != nil }
    let confirmationA = try #require(model.pendingUncertainAcknowledgement)

    // Another window acknowledges A and starts attempt B, which also ends uncertain.
    _ = try await threadCoordinator.acknowledgeNotSent(
      model.group, attempt: confirmationA.attempt, owner: env.owner)
    let unlocked = try await env.threads.read(saved.id, owner: env.owner)
    _ = try await threadCoordinator.start(unlocked, owner: env.owner)
    await waitUntil {
      if let current = model.pendingUncertainAcknowledgement {
        return current.attempt != confirmationA.attempt
      }
      return false
    }
    let confirmationB = try #require(model.pendingUncertainAcknowledgement)
    #expect(confirmationB.attempt != confirmationA.attempt)

    // Submitting frozen confirmation A (or raw attempt A) must NOT unlock B.
    await model.acknowledgeNotSent(confirmationA)
    #expect(model.conflict)
    #expect(model.pendingUncertainAcknowledgement == confirmationB)

    await model.acknowledgeNotSent(attempt: confirmationA.attempt)
    #expect(model.pendingUncertainAcknowledgement == confirmationB)

    // Submitting confirmation B unlocks B once; repeating it is rejected cleanly.
    await model.acknowledgeNotSent(confirmationB)
    #expect(model.pendingUncertainAcknowledgement == nil)
    await model.acknowledgeNotSent(confirmationB)
    #expect(model.conflict)
  }

  @Test func continuationSaveAdoptsRevisionBeforeRestoreSoCancelNeverLeavesDanglingAttachmentRefs()
    async throws
  {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let pngFile = env.root.appendingPathComponent("cont.png")
    try writeSyntheticPNG(to: pngFile)
    let attachment = try env.attachments.importFile(
      from: pngFile, owner: env.owner.id, contentType: "image/png")
    let attachmentURL = try env.attachments.url(for: attachment, owner: env.owner.id)
    #expect(FileManager.default.fileExists(atPath: attachmentURL.path))

    let unsavedContinuation = ThreadDraft(
      owner: env.owner.id,
      items: [
        Draft(owner: env.owner.id, target: .newPost, text: "Continued", attachments: [attachment]),
        Draft(owner: env.owner.id, target: .newPost, text: ""),
      ])

    let backend = RecordingPublishBackend()
    let publish = try env.makeCoordinator(backend: backend)
    let threadCoordinator = ThreadPublishCoordinator(
      threads: env.threads, drafts: env.drafts, publishing: publish, verifier: backend)
    let wrappedThreads = InterceptingThreadDraftStore(base: env.threads)
    let model = ThreadComposerModel(
      owner: env.owner, group: unsavedContinuation, threads: wrappedThreads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)

    // Cancel the reload task immediately after threads.save commits (before restore completes).
    let afterSavePause = PauseGate()
    await wrappedThreads.setHooks(afterSave: { _ in
      await afterSavePause.pause()
    })
    let reloadTask = Task { await model.reload() }
    await afterSavePause.entered()
    reloadTask.cancel()
    await afterSavePause.release()
    await reloadTask.value

    // Revision MUST already be adopted on the model even though restore was cancelled.
    let committedRevision = try #require(model.group.revision)

    // Retry reload now reads the committed thread cleanly instead of hitting DraftError.changed.
    await wrappedThreads.setHooks()
    await model.reload()
    #expect(!model.failed)
    #expect(model.group.revision == committedRevision)
    #expect(FileManager.default.fileExists(atPath: attachmentURL.path))

    // Discarding now deletes BOTH the committed DB thread and the attachment file cleanly.
    #expect(await model.discardOnClose())
    #expect(model.deleted)
    #expect(!FileManager.default.fileExists(atPath: attachmentURL.path))
    await #expect(throws: DraftError.notFound) {
      _ = try await env.threads.read(unsavedContinuation.id, owner: env.owner)
    }
  }

  @Test func typingIntoExistingPartWhileAddPartSaveIsInFlightIsBufferedAndPreserved() async throws {
    let env = try await makeEnvironment()
    defer { env.cleanup() }
    let saved = try await env.threads.save(
      ThreadDraft(
        owner: env.owner.id,
        items: [
          Draft(owner: env.owner.id, target: .newPost, text: "First"),
          Draft(owner: env.owner.id, target: .newPost, text: "Second"),
        ]),
      owner: env.owner)
    let p1 = saved.items[0].id

    let backend = RecordingPublishBackend()
    let publish = try env.makeCoordinator(backend: backend)
    let threadCoordinator = ThreadPublishCoordinator(
      threads: env.threads, drafts: env.drafts, publishing: publish, verifier: backend)
    let wrappedThreads = InterceptingThreadDraftStore(base: env.threads)
    let model = ThreadComposerModel(
      owner: env.owner, group: saved, threads: wrappedThreads, drafts: env.drafts,
      attachments: env.attachments, coordinator: threadCoordinator, publishingAvailable: true)
    await model.reload()

    let saveGate = PauseGate()
    await wrappedThreads.setHooks(beforeSave: { await saveGate.pause() })

    let addTask = Task { await model.add() }
    await saveGate.entered()

    // Keystrokes arriving while add() is saving must be accepted and retained, not dropped.
    model.setText("First + typed during add", for: p1)
    #expect(model.text(for: p1) == "First + typed during add")

    await saveGate.release()
    let addedID = try #require(await addTask.value)
    #expect(model.group.items.count == 3)
    #expect(model.group.items.last?.id == addedID)
    #expect(model.text(for: p1) == "First + typed during add")
    #expect(model.textEdits[p1] == "First + typed during add")
    #expect(model.needsCloseConfirmation)

    // Saving commits the buffered text durably.
    await wrappedThreads.setHooks()
    #expect(await model.finishEditing())
    let persisted = try await env.threads.read(saved.id, owner: env.owner)
    #expect(persisted.items.count == 3)
    #expect(persisted.items[0].text == "First + typed during add")

    // If add() fails while the user types into Part 1, Part 4 rolls back while Part 1's edit stays.
    let failingGate = PauseGate()
    await wrappedThreads.setHooks(beforeSave: {
      await failingGate.pause()
      throw URLError(.cannotWriteToFile)
    })
    let failedAddTask = Task { await model.add() }
    await failingGate.entered()
    model.setText("First + kept after failed add", for: p1)
    await failingGate.release()
    #expect(await failedAddTask.value == nil)
    #expect(model.group.items.count == 3)
    #expect(model.text(for: p1) == "First + kept after failed add")
    #expect(model.textEdits[p1] == "First + kept after failed add")
    #expect(model.needsCloseConfirmation)
  }
}
