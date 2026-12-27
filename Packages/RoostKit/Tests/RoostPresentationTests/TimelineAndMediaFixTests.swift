import AVFoundation
import Foundation
import RoostAppleBridges
import RoostApplication
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostText
import SwiftUI
import Testing

@testable import RoostUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Test Doubles

private actor StubImageLoader: ImageLoading {
  enum Failure: Error { case failed }

  private var gate: CheckedContinuation<Void, Never>?
  private var loadStartedContinuation: CheckedContinuation<Void, Never>?
  private var shouldSuspendLoad: Bool
  private var didStartLoad = false

  init(suspendLoad: Bool = false) {
    self.shouldSuspendLoad = suspendLoad
  }

  nonisolated func validateAccess(_ access: ImageAccess) async throws {}

  func preview(_ request: ImageRequest) async throws -> LoadedImage? { nil }

  func load(_ request: ImageRequest) async throws -> LoadedImage {
    didStartLoad = true
    loadStartedContinuation?.resume()
    loadStartedContinuation = nil
    if shouldSuspendLoad {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        gate = continuation
      }
    }
    throw Failure.failed
  }

  func waitForLoadStart() async {
    if didStartLoad { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      loadStartedContinuation = continuation
    }
  }

  func failPendingLoad() {
    shouldSuspendLoad = false
    gate?.resume()
    gate = nil
  }
}

@MainActor
private final class ControlledFilterScanSource: LoadedPostFilterSource {
  var filterIsActive: Bool
  var filterMatchCount: Int
  var olderPageCursor: String?
  var nextResults: [LoadedPostFilterScan.PageResult]
  private(set) var loadCount = 0

  init(
    active: Bool = true,
    matchCount: Int = 0,
    cursor: String? = "cursor-1",
    results: [LoadedPostFilterScan.PageResult] = [.loaded]
  ) {
    self.filterIsActive = active
    self.filterMatchCount = matchCount
    self.olderPageCursor = cursor
    self.nextResults = results
  }

  func loadOlderPage() async -> LoadedPostFilterScan.PageResult {
    loadCount += 1
    if !nextResults.isEmpty {
      let result = nextResults.removeFirst()
      if result == .loaded {
        filterMatchCount += 1
      }
      return result
    }
    return .stopped
  }
}

@MainActor
private final class ControlledGalleryAudioLease: GalleryAudioLease {
  private(set) var released = false
  func release() { released = true }
}

@MainActor
private final class ControlledPlaybackSession: InlinePlaybackSession {
  var player: AVPlayer? { nil }
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var position: Double?
  private(set) var playCount = 0
  private(set) var pauseCount = 0
  private(set) var stopCount = 0
  private(set) var updateCount = 0
  private(set) var seekRequests: [Double] = []
  private var seekStarted: CheckedContinuation<Void, Never>?
  private var seekCompletion: CheckedContinuation<Void, Never>?
  var suspendSeek: Bool

  init(suspendSeek: Bool = true) {
    self.suspendSeek = suspendSeek
  }

  func observeAccessLog(
    surface: PlaybackSurface, kind: PlaybackMediaKind,
    onSample: @escaping @MainActor @Sendable (VideoPlaybackAccessSample) -> Void
  ) {}

  func seek(to seconds: Double) async {
    seekRequests.append(seconds)
    position = seconds
    seekStarted?.resume()
    seekStarted = nil
    if suspendSeek {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        seekCompletion = continuation
      }
    }
  }

  func waitForSeekStart() async {
    if !seekRequests.isEmpty { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      seekStarted = continuation
    }
  }

  func resumeSeek() {
    suspendSeek = false
    seekCompletion?.resume()
    seekCompletion = nil
  }

  func update(_ plan: PlaybackPlan) { updateCount += 1 }
  func play() { playCount += 1 }
  func pause() { pauseCount += 1 }
  func stop() {
    stopCount += 1
    resumeSeek()
  }
}

private actor ScriptedWindowSource: TimelineDataSource {
  enum Step: Sendable {
    case offline
    case succeed(entries: [TimelineEntry], posts: [PostPatch], bottomCursor: String?, clear: Bool)
  }

  private var steps: [Step]
  private(set) var tickets: [TimelineLoadTicket] = []

  init(_ steps: [Step]) {
    self.steps = steps
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    tickets.append(ticket)
    let step =
      steps.isEmpty
      ? .succeed(entries: [], posts: [], bottomCursor: nil, clear: false) : steps.removeFirst()
    switch step {
    case .offline:
      throw URLError(.notConnectedToInternet)
    case .succeed(let entries, let posts, let bottomCursor, let clear):
      var instructions: [TimelineInstruction] = []
      if clear { instructions.append(.clear) }
      if !entries.isEmpty { instructions.append(.add(entries)) }
      var cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
      if let bottomCursor {
        cursors[.bottom] = .value(TimelineCursor(token: bottomCursor))
      }
      var entities = EntityDelta()
      entities.posts = posts
      let batch = NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction,
          instructions: instructions, cursors: cursors),
        issues: [])
      let lease = RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation)
      return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
    }
  }

  func validate(_ lease: RequestLease) {}
}

private actor StubFeedbackService: TimelineFeedbackServing {
  private(set) var performed: [(FeedbackPosition, String?)] = []
  func state(_ position: FeedbackPosition) async -> FeedbackState? { nil }
  func perform(_ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool)
    async -> FeedbackState?
  {
    performed.append((position, key))
    return nil
  }
  nonisolated func mayHaveState(_ position: FeedbackPosition) -> Bool { false }
}

// MARK: - Regression Tests

@MainActor
struct TimelineAndMediaFixTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-fix8-owner"), sessionGeneration: 1)

  private static func waitUntil(
    _ condition: @escaping @MainActor () -> Bool,
    iterations: Int = 400
  ) async throws {
    for _ in 0..<iterations {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for condition")
  }

  private static func makePost(
    _ id: String,
    text: String = "Synthetic post",
    media: [Media] = [],
    filtered: FilterNotice? = nil,
    mediaWarning: PostMediaWarning? = nil,
    possiblySensitive: Bool? = nil,
    appearance: PostAppearance? = nil
  ) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: id),
      owner: owner,
      revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "SYNTHETIC-author-\(id)"),
        name: "Synthetic Author",
        username: "synthetic_author",
        avatar: nil,
        bio: nil,
        followers: nil,
        following: nil,
        available: true),
      text: AttributedString(text),
      createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      counts: [:],
      media: media,
      quote: nil,
      repostedBy: nil,
      article: nil,
      available: true,
      filtered: filtered,
      mediaWarning: mediaWarning,
      possiblySensitive: possiblySensitive,
      restrictions: appearance.map {
        EffectivePostRestrictions(
          appearance: $0,
          content: nil,
          chain: [],
          available: true,
          warning: mediaWarning,
          possiblySensitive: possiblySensitive,
          downloads: [:])
      })
  }

  private static func makeImageMedia(_ id: String, alt: String? = "Alt text") -> Media {
    Media(
      id: .remote(id),
      kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/\(id).jpg"),
      alt: alt,
      width: 1200,
      height: 800,
      durationMilliseconds: nil,
      variants: [])
  }

  private static func makeHLSVideoMedia(_ id: String, durationSeconds: Int = 120) -> Media {
    Media(
      id: .remote(id),
      kind: .video,
      previewURL: URL(string: "https://pbs.twimg.com/ext_tw_video_thumb/\(id)/pu/img/thumb.jpg"),
      alt: nil,
      width: 1280,
      height: 720,
      durationMilliseconds: durationSeconds * 1_000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/ext_tw_video/\(id)/pl/master.m3u8")!,
          contentType: "application/x-mpegURL",
          bitrate: nil)
      ])
  }

  private static func makeWindowBatchEntries(
    query: QueryIdentity, range: ClosedRange<Int>
  ) -> ([TimelineEntry], [PostPatch]) {
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for i in range {
      let id = PostIdentity(postID: "SYNTHETIC-win-\(i)")
      var patch = PostPatch(id: id)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Window item \(i)", textRevision: "r1", indexUnit: .utf16, entities: [])))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(i)"),
          sortIndex: "\(10_000 - i)",
          content: .item(.post(.present(id), repost: nil))))
      posts.append(patch)
    }
    return (entries, posts)
  }

  // MARK: - T02-06: Unknown unrendered cards must not strip trailing short links

  @Test func t02_06_unknownBareCardDoesNotEraseTrailingShortLink() throws {
    let shortURL = "https://t.co/bareplayer1"
    let expandedURL = "https://example.com/watch"
    func documentFor(_ text: String) -> TextDocument {
      let range = (text as NSString).range(of: shortURL, options: .backwards)
      let entity = TextEntity(
        range: TextOffsets(range.location, range.location + range.length),
        kind: .url,
        textRevision: "r1",
        rawURL: shortURL,
        expandedURL: expandedURL,
        display: "example.com/watch")
      return TextDocument(
        rawText: text, textRevision: "r1", indexUnit: .utf16, entities: [entity])
    }

    // Bare unknown card (`player` / `unified_card`) with t.co URL and no title/summary renders
    // nothing, so the link MUST stay visible and clickable.
    var unknownCardPost = PostRecord(id: PostIdentity(postID: "SYNTHETIC-t02-06-unknown"))
    unknownCardPost.card = PostCard(
      kind: .unknown("player"),
      url: try #require(URL(string: shortURL)))
    #expect(PostCardGeometry.visibleLinkURL(try #require(unknownCardPost.card)) == nil)

    let linkOnlyDoc = PostAttachmentLinks.document(documentFor(shortURL), post: unknownCardPost)
    #expect(linkOnlyDoc.entities.first?.associatedAttachment == false)
    let linkOnlyRendered = TextRenderer.render(linkOnlyDoc, recognizeEntities: false)
    #expect(linkOnlyRendered.text == "example.com/watch")
    #expect(linkOnlyRendered.runs.contains { $0.target?.url?.absoluteString == expandedURL })

    let prefixedDoc = PostAttachmentLinks.document(
      documentFor("Watch \(shortURL)"), post: unknownCardPost)
    let prefixedRendered = TextRenderer.render(prefixedDoc, recognizeEntities: false)
    #expect(prefixedRendered.text == "Watch example.com/watch")
    #expect(prefixedRendered.runs.contains { $0.target?.url?.absoluteString == expandedURL })

    // Whitespace-only title on unknown t.co card also does not render visibly.
    var whitespaceUnknownPost = PostRecord(id: PostIdentity(postID: "SYNTHETIC-t02-06-ws"))
    whitespaceUnknownPost.card = PostCard(
      kind: .unknown("unified_card"),
      url: try #require(URL(string: shortURL)),
      title: "   ")
    #expect(PostCardGeometry.visibleLinkURL(try #require(whitespaceUnknownPost.card)) == nil)
    let wsRendered = TextRenderer.render(
      PostAttachmentLinks.document(documentFor(shortURL), post: whitespaceUnknownPost),
      recognizeEntities: false)
    #expect(wsRendered.runs.contains { $0.target?.url?.absoluteString == expandedURL })

    // Mid-text same link stays even when a visible summary card is present.
    var summaryPost = PostRecord(id: PostIdentity(postID: "SYNTHETIC-t02-06-summary"))
    summaryPost.card = PostCard(
      kind: .summary,
      url: try #require(URL(string: shortURL)),
      title: "Example Article")
    #expect(PostCardGeometry.visibleLinkURL(try #require(summaryPost.card)) != nil)

    let trailingSummaryRendered = TextRenderer.render(
      PostAttachmentLinks.document(documentFor("Read \(shortURL)"), post: summaryPost),
      recognizeEntities: false)
    #expect(trailingSummaryRendered.text == "Read ")

    let midTextSummaryRendered = TextRenderer.render(
      PostAttachmentLinks.document(documentFor("See \(shortURL) now"), post: summaryPost),
      recognizeEntities: false)
    #expect(midTextSummaryRendered.text == "See example.com/watch now")
    #expect(midTextSummaryRendered.runs.contains { $0.target?.url?.absoluteString == expandedURL })

    // Unknown card WITH a real title renders visibly, so trailing short link associates.
    var titledUnknownPost = PostRecord(id: PostIdentity(postID: "SYNTHETIC-t02-06-titled"))
    titledUnknownPost.card = PostCard(
      kind: .unknown("unified_card"),
      url: try #require(URL(string: shortURL)),
      title: "Card Title")
    #expect(PostCardGeometry.visibleLinkURL(try #require(titledUnknownPost.card)) != nil)
    let titledRendered = TextRenderer.render(
      PostAttachmentLinks.document(documentFor("Check \(shortURL)"), post: titledUnknownPost),
      recognizeEntities: false)
    #expect(titledRendered.text == "Check ")
  }

  // MARK: - T05-35: Media deep link must respect local filter folding & filter revision

  @Test func t05_35_mediaDeepLinkBlocksUnrevealedFilteredPostAndStaleFilterRevision() {
    let focalID = PostIdentity(postID: "SYNTHETIC-t05-35-focal")
    let query = QueryIdentity(account: Self.owner.id, timeline: .post, owner: focalID.postID)
    let photo = Self.makeImageMedia("SYNTHETIC-t05-35-img")
    let notice = FilterNotice(rule: "mute-word", source: "Local filter", summary: "mute-word")

    let filteredFocal = Self.makePost(focalID.postID, media: [photo], filtered: notice)
    let unfilteredDuplicate = Self.makePost(focalID.postID, media: [photo], filtered: nil)
    let focalRow = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "focal-entry"),
      pinned: false,
      children: [TimelineChildRow(id: "focal-child", content: .post(filteredFocal))],
      occurrences: [],
      focalChildID: "focal-child")
    let duplicateRow = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "dup-entry"),
      pinned: false,
      children: [TimelineChildRow(id: "dup-child", content: .post(unfilteredDuplicate))],
      occurrences: [])

    // 1. Unrevealed filtered focal post is blocked and never falls back to duplicate row.
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: focalID,
        index: 0,
        rows: [focalRow, duplicateRow],
        revealedPosts: [],
        acceptedFilterRevision: 5,
        expectedFilterRevision: 5) == nil)

    // 2. While re-projecting (acceptedFilterRevision != expectedFilterRevision), even an
    //    unfiltered post is blocked until projection settles.
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: focalID,
        index: 0,
        rows: [duplicateRow],
        revealedPosts: [],
        acceptedFilterRevision: 4,
        expectedFilterRevision: 5) == nil)
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: focalID,
        index: 0,
        rows: [duplicateRow],
        revealedPosts: [],
        acceptedFilterRevision: nil,
        expectedFilterRevision: 0) == nil)

    // 3. Explicitly revealed post at the current accepted filter revision is allowed.
    let revealedSelection = TimelinePageView.mediaDeepLinkSelection(
      focalPostID: focalID,
      index: 0,
      rows: [focalRow],
      revealedPosts: [focalID.postID],
      acceptedFilterRevision: 5,
      expectedFilterRevision: 5)
    #expect(revealedSelection?.media.id == photo.id)
    #expect(revealedSelection?.post == focalID)

    // 4. Independent sensitive media warning still blocks even when local filter is revealed.
    let warnedPost = Self.makePost(
      focalID.postID,
      media: [photo],
      filtered: notice,
      mediaWarning: PostMediaWarning(title: "Sensitive", text: "Warning"))
    let warnedRow = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "warned-entry"),
      pinned: false,
      children: [TimelineChildRow(id: "focal-child", content: .post(warnedPost))],
      occurrences: [],
      focalChildID: "focal-child")
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: focalID,
        index: 0,
        rows: [warnedRow],
        revealedPosts: [focalID.postID],
        acceptedFilterRevision: 5,
        expectedFilterRevision: 5) == nil)
  }

  // MARK: - T05-37: readStartedAt propagated through signatures and TimelineRowView.==

  @Test func t05_37_readStartedAtTrackedForBarrierRowsAndListDiscoveryEquality() {
    let listSummary = ListSummary(id: "list-42", name: "Swift Engineers", following: false)
    let communitySummary = CommunitySummary(id: "comm-7", name: "Swift Community")

    let listQuery = QueryIdentity(account: Self.owner.id, timeline: .list, owner: "list-42")
    let discoveryQuery = QueryIdentity(account: Self.owner.id, timeline: .listDiscovery)
    let communityQuery = QueryIdentity(
      account: Self.owner.id, timeline: .community, owner: "comm-7")
    let homeQuery = QueryIdentity(account: Self.owner.id, timeline: .home)

    let listHeaderRow = TimelineEntryRow(
      id: EntryIdentity(query: listQuery, entryID: "header"),
      pinned: false,
      children: [TimelineChildRow(id: "h", content: .list(listSummary))],
      occurrences: [])
    let discoveryRow = TimelineEntryRow(
      id: EntryIdentity(query: discoveryQuery, entryID: "disc-1"),
      pinned: false,
      children: [TimelineChildRow(id: "d", content: .list(listSummary))],
      occurrences: [])
    let communityHeaderRow = TimelineEntryRow(
      id: EntryIdentity(query: communityQuery, entryID: "comm-header"),
      pinned: false,
      children: [TimelineChildRow(id: "c", content: .community(communitySummary))],
      occurrences: [])
    let postRow = TimelineEntryRow(
      id: EntryIdentity(query: homeQuery, entryID: "post-1"),
      pinned: false,
      children: [TimelineChildRow(id: "p", content: .post(Self.makePost("p1")))],
      occurrences: [])

    #expect(TimelinePageView.rowUsesReadStartedAt(listHeaderRow, query: listQuery))
    #expect(TimelinePageView.rowUsesReadStartedAt(discoveryRow, query: discoveryQuery))
    #expect(TimelinePageView.rowUsesReadStartedAt(communityHeaderRow, query: communityQuery))
    #expect(!TimelinePageView.rowUsesReadStartedAt(postRow, query: homeQuery))
    #expect(!TimelinePageView.rowUsesReadStartedAt(postRow, query: listQuery))

    let t1 = ContinuousClock.now
    let t2 = t1.advanced(by: .seconds(2))
    let version = UUID()
    let renderingID = UUID()
    let model = TimelinePageModel()
    let images = StubImageLoader()
    let env = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    let scope = ReadingZoomScope(owner: Self.owner)

    // Same-content reload on .listDiscovery must compare unequal when readStartedAt advances.
    let discBefore = TimelineRowView(
      row: discoveryRow, version: version, focused: false, query: discoveryQuery,
      account: Self.owner, model: model, renderingID: renderingID, images: images,
      environment: env, scope: scope, revealedPosts: [], loads: [:], readStartedAt: t1,
      canReadEarlier: false, windowLoading: false, showsWindowGaps: true,
      reveal: { _ in }, openMedia: { _, _, _, _, _ in })
    let discAfter = TimelineRowView(
      row: discoveryRow, version: version, focused: false, query: discoveryQuery,
      account: Self.owner, model: model, renderingID: renderingID, images: images,
      environment: env, scope: scope, revealedPosts: [], loads: [:], readStartedAt: t2,
      canReadEarlier: false, windowLoading: false, showsWindowGaps: true,
      reveal: { _ in }, openMedia: { _, _, _, _, _ in })
    #expect(discBefore != discAfter)

    // Ordinary home rows ignore readStartedAt in Equatable to prevent spurious redraws.
    let homeBefore = TimelineRowView(
      row: postRow, version: version, focused: false, query: homeQuery,
      account: Self.owner, model: model, renderingID: renderingID, images: images,
      environment: env, scope: scope, revealedPosts: [], loads: [:], readStartedAt: t1,
      canReadEarlier: false, windowLoading: false, showsWindowGaps: true,
      reveal: { _ in }, openMedia: { _, _, _, _, _ in })
    let homeAfter = TimelineRowView(
      row: postRow, version: version, focused: false, query: homeQuery,
      account: Self.owner, model: model, renderingID: renderingID, images: images,
      environment: env, scope: scope, revealedPosts: [], loads: [:], readStartedAt: t2,
      canReadEarlier: false, windowLoading: false, showsWindowGaps: true,
      reveal: { _ in }, openMedia: { _, _, _, _, _ in })
    #expect(homeBefore == homeAfter)

    #if canImport(UIKit)
      let sigHeader1 = TimelineListItemSignature.localSearchCommunityHeader(
        community: communitySummary, readStartedAt: t1)
      let sigHeader2 = TimelineListItemSignature.localSearchCommunityHeader(
        community: communitySummary, readStartedAt: t2)
      #expect(sigHeader1 != sigHeader2)

      let sigRow1 = TimelineListItemSignature.row(
        version: version, focused: false, revealedPosts: [], loads: [:], readStartedAt: t1,
        canReadEarlier: false, windowLoading: false, showsWindowGaps: true, isPreheated: false,
        mediaGrid: false, section: .full)
      let sigRow2 = TimelineListItemSignature.row(
        version: version, focused: false, revealedPosts: [], loads: [:], readStartedAt: t2,
        canReadEarlier: false, windowLoading: false, showsWindowGaps: true, isPreheated: false,
        mediaGrid: false, section: .full)
      #expect(sigRow1 != sigRow2)
    #endif
  }

  // MARK: - T01-07: LoadedPostFilterScan.resume immediately reset must stay idle with 0 reads

  @Test func t01_07_filterScanResumeImmediatelyResetDoesZeroReadsAndStaysIdle() async {
    // Case 1: With cursor present
    let scanWithCursor = LoadedPostFilterScan()
    let sourceWithCursor = ControlledFilterScanSource(active: true, cursor: "bottom-cursor-1")
    scanWithCursor.resume(sourceWithCursor)
    let oldRoundWithCursor = scanWithCursor.round
    scanWithCursor.reset()
    await oldRoundWithCursor?.value
    #expect(sourceWithCursor.loadCount == 0)
    #expect(scanWithCursor.phase == .idle)

    // Case 2: Without cursor (must NOT wrongly transition to .finished)
    let scanWithoutCursor = LoadedPostFilterScan()
    let sourceWithoutCursor = ControlledFilterScanSource(active: true, cursor: nil)
    scanWithoutCursor.resume(sourceWithoutCursor)
    let oldRoundWithoutCursor = scanWithoutCursor.round
    scanWithoutCursor.reset()
    await oldRoundWithoutCursor?.value
    #expect(sourceWithoutCursor.loadCount == 0)
    #expect(scanWithoutCursor.phase == .idle)

    // Control: Uncancelled resume loads normally
    let activeScan = LoadedPostFilterScan()
    let activeSource = ControlledFilterScanSource(active: true, cursor: "c1", results: [.loaded])
    activeScan.resume(activeSource)
    await activeScan.round?.value
    #expect(activeSource.loadCount == 1)
    #expect(activeScan.phase == .finished)
  }

  // MARK: - T05-22: Offline window navigation retries via loadWindow/beginWindow on reconnect

  @Test func t05_22_offlineLaterWindowRetriesWithOriginalCheckpointAfterBackgroundReconnect()
    async throws
  {
    let query = QueryIdentity(account: Self.owner.id, timeline: .home)

    // Build > 300 items across refresh + append so TimelineWindow trims and sets laterWindow
    // while clearing the .bottom cursor.
    let firstPage = Self.makeWindowBatchEntries(query: query, range: 1...180)
    let secondPage = Self.makeWindowBatchEntries(query: query, range: 181...340)
    let laterWindowPage = Self.makeWindowBatchEntries(query: query, range: 201...260)

    let source = ScriptedWindowSource([
      .succeed(
        entries: firstPage.0, posts: firstPage.1, bottomCursor: "cursor-page-2", clear: true),
      .succeed(
        entries: secondPage.0, posts: secondPage.1, bottomCursor: "cursor-page-3", clear: false),
      .offline,
      .succeed(
        entries: laterWindowPage.0, posts: laterWindowPage.1, bottomCursor: "cursor-page-4",
        clear: false),
    ])

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(
      query: query, account: Self.owner, reader: reader, refresh: true, sceneActive: true,
      filters: .none, path: NetworkPathState(generation: 1, isSatisfied: true))
    try await Self.waitUntil {
      model.phase == .ready && !model.hasActiveLoad && model.jobs.isEmpty
        && model.state?.lastRefresh != nil
    }

    // Pin viewport near the top so trimming trims the bottom and creates laterWindow + clears .bottom.
    model.recordViewportAnchor(
      ViewportAnchor(entryID: "entry-1", offset: 0), renderingID: model.renderingID)
    model.load(.append)
    try await Self.waitUntil {
      !model.hasActiveLoad && model.jobs.isEmpty && model.state?.laterWindow != nil
    }

    let checkpoint = try #require(model.state?.laterWindow)
    #expect(model.state?.cursors[.bottom] == nil)
    #expect(checkpoint.direction == .append)
    #expect(checkpoint.cursor?.token == "cursor-page-2")

    // Go offline and request later window navigation -> fails offline and preserves window intent.
    model.networkPath(
      NetworkPathState(generation: 2, isSatisfied: false), renderingID: model.renderingID)
    model.loadWindow(later: true)
    try await Self.waitUntil {
      !model.hasActiveLoad && model.jobs.isEmpty && !model.awaitingPath.isEmpty
    }

    let savedIntent = try #require(model.awaitingPath[checkpoint.direction])
    #expect(savedIntent.window?.later == true)
    #expect(savedIntent.window?.checkpoint == checkpoint)

    // Reconnect in background, then resume scene -> retries ONCE via beginWindow with exact cursor.
    model.sceneActivity(false, renderingID: model.renderingID)
    model.networkPath(
      NetworkPathState(generation: 3, isSatisfied: true), renderingID: model.renderingID)
    #expect(await source.tickets.count == 3)

    model.sceneActivity(true, renderingID: model.renderingID)
    try await Self.waitUntil {
      !model.hasActiveLoad && model.jobs.isEmpty && model.awaitingPath.isEmpty
    }

    let tickets = await source.tickets
    #expect(tickets.count == 4)
    let retryTicket = try #require(tickets.last)
    #expect(retryTicket.direction == checkpoint.direction)
    #expect(retryTicket.cursor == checkpoint.cursor)
    #expect(retryTicket.windowCheckpoint == checkpoint)
  }

  @Test func t05_22_offlineEarlierWindowRetriesWithEarlierCheckpointNotBottomCursor()
    async throws
  {
    let query = QueryIdentity(account: Self.owner.id, timeline: .home)

    // Load 3 pages with viewport anchored at the tail so TimelineWindow trims the top and sets
    // earlierWindow while keeping a live .bottom cursor!
    let page1 = Self.makeWindowBatchEntries(query: query, range: 1...120)
    let page2 = Self.makeWindowBatchEntries(query: query, range: 121...240)
    let page3 = Self.makeWindowBatchEntries(query: query, range: 241...380)
    let earlierRetryPage = Self.makeWindowBatchEntries(query: query, range: 1...120)

    let source = ScriptedWindowSource([
      .succeed(entries: page1.0, posts: page1.1, bottomCursor: "cursor-2", clear: true),
      .succeed(entries: page2.0, posts: page2.1, bottomCursor: "cursor-3", clear: false),
      .succeed(entries: page3.0, posts: page3.1, bottomCursor: "cursor-4", clear: false),
      .offline,
      .succeed(
        entries: earlierRetryPage.0, posts: earlierRetryPage.1, bottomCursor: "cursor-2b",
        clear: false),
    ])

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(
      query: query, account: Self.owner, reader: reader, refresh: true, sceneActive: true,
      filters: .none, path: NetworkPathState(generation: 1, isSatisfied: true))
    try await Self.waitUntil {
      model.phase == .ready && !model.hasActiveLoad && model.jobs.isEmpty
        && model.state?.lastRefresh != nil
    }

    model.recordViewportAnchor(
      ViewportAnchor(entryID: "entry-120", offset: 0), renderingID: model.renderingID)
    model.load(.append)
    try await Self.waitUntil {
      !model.hasActiveLoad && model.jobs.isEmpty
        && model.state?.cursors[.bottom]?.token == "cursor-3"
    }

    model.recordViewportAnchor(
      ViewportAnchor(entryID: "entry-240", offset: 0), renderingID: model.renderingID)
    model.load(.append)
    try await Self.waitUntil {
      !model.hasActiveLoad && model.jobs.isEmpty && model.state?.earlierWindow != nil
    }

    let earlier = try #require(model.state?.earlierWindow)
    #expect(model.state?.cursors[.bottom]?.token == "cursor-4")

    // Go offline and request earlier window -> fails offline, then reconnect retries via beginWindow.
    model.networkPath(
      NetworkPathState(generation: 2, isSatisfied: false), renderingID: model.renderingID)
    model.loadWindow(later: false)
    try await Self.waitUntil {
      !model.hasActiveLoad && model.jobs.isEmpty && !model.awaitingPath.isEmpty
    }

    model.networkPath(
      NetworkPathState(generation: 3, isSatisfied: true), renderingID: model.renderingID)
    try await Self.waitUntil {
      !model.hasActiveLoad && model.jobs.isEmpty && model.awaitingPath.isEmpty
    }

    let tickets = await source.tickets
    #expect(tickets.count == 5)
    let retryTicket = try #require(tickets.last)
    #expect(retryTicket.windowCheckpoint == earlier)
    #expect(retryTicket.cursor == earlier.cursor)
    #expect(retryTicket.cursor?.token != "cursor-4")
  }

  // MARK: - U03-85: Revoking viewing access resets zoom & restores dismissability

  @Test func u03_85_revokingAccessResetsBridgeZoomAndBlocksStaleZoomCallbacks() {
    let bridge = GalleryPresentationBridge()
    bridge.updateViewingAllowed(true)
    bridge.setCurrentPhotoZoomed(true)
    #expect(bridge.isCurrentPhotoZoomed == true)
    #expect(
      GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .image,
        isCurrentPhotoZoomed: bridge.isCurrentMediaViewable && bridge.isCurrentPhotoZoomed,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: false) == false)

    // Access revoked while zoomed and chrome hidden: zoom clears and interactive dismiss unlocks.
    bridge.updateViewingAllowed(false)
    #expect(bridge.isCurrentMediaViewable == false)
    #expect(bridge.isCurrentPhotoZoomed == false)
    #expect(
      GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .image,
        isCurrentPhotoZoomed: bridge.isCurrentMediaViewable && bridge.isCurrentPhotoZoomed,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: false) == true)

    // Late/stale zoom notification while restricted must NOT re-lock dismissal.
    bridge.setCurrentPhotoZoomed(true)
    #expect(bridge.isCurrentPhotoZoomed == false)
    #expect(
      GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .image,
        isCurrentPhotoZoomed: bridge.isCurrentMediaViewable && bridge.isCurrentPhotoZoomed,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: false) == true)
  }

  // MARK: - U03-01: Per-item media gating in save results and paging controller

  @Test func u03_01_perItemMediaAccessGatesSaveResultsThumbnailsAndAlt() throws {
    let mediaA = Self.makeImageMedia("SYNTHETIC-u03-01-a", alt: "Visible A")
    let mediaB = Self.makeImageMedia("SYNTHETIC-u03-01-b", alt: "Revoked B")

    // Only A remains in the post's allowed membership set; B is revoked.
    let access = MediaAccess(
      warning: nil,
      isRevealed: false,
      available: true,
      downloads: [mediaA.id: .allowed],
      requiresMembership: true)
    #expect(access.canView(mediaA) == true)
    #expect(access.canView(mediaB) == false)

    #expect(
      MediaSaveResultsView.allowsMediaDisplay(
        mediaA, allowed: true, canViewMedia: { access.canView($0) }) == true)
    #expect(
      MediaSaveResultsView.allowsMediaDisplay(
        mediaB, allowed: true, canViewMedia: { access.canView($0) }) == false)
    #expect(
      MediaSaveResultsView.allowsMediaDisplay(
        mediaA, allowed: false, canViewMedia: { access.canView($0) }) == false)

    // Row content preview (both thumbnail AND ALT) is blocked when allowed == false OR failed
    // due to visibility/restriction.
    #expect(MediaSaveResultRow.allowsContentPreview(allowed: true, state: .pending) == true)
    #expect(MediaSaveResultRow.allowsContentPreview(allowed: false, state: .pending) == false)
    #expect(
      MediaSaveResultRow.allowsContentPreview(allowed: true, state: .failed(.contentRestricted))
        == false)
    #expect(
      MediaSaveResultRow.allowsContentPreview(allowed: true, state: .failed(.visibilityUnknown))
        == false)
    #expect(
      MediaSaveResultRow.allowsContentPreview(allowed: true, state: .failed(.visibilityReadFailed))
        == false)

    #if canImport(UIKit)
      let pager = GalleryPagingViewController<Text>()
      pager.loadViewIfNeeded()
      pager.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
      pager.view.layoutIfNeeded()

      pager.update(
        collection: [mediaA, mediaB],
        selectedID: mediaA.id,
        allowedIDs: [mediaA.id, mediaB.id],
        isScrollEnabled: true,
        reduceMotion: true
      ) { media in
        Text(verbatim: String(describing: media.id))
      }
      let initialControllerA = try #require(pager.pages[mediaA.id])
      let initialControllerB = try #require(pager.pages[mediaB.id])

      // Revoke B while A remains allowed: A's host controller stays uninterrupted while B's host
      // controller is torn down and replaced synchronously so stale decoded imagery cannot leak.
      pager.update(
        collection: [mediaA, mediaB],
        selectedID: mediaA.id,
        allowedIDs: [mediaA.id],
        isScrollEnabled: true,
        reduceMotion: true
      ) { media in
        Text(verbatim: String(describing: media.id))
      }
      #expect(pager.pages[mediaA.id] === initialControllerA)
      #expect(pager.pages[mediaB.id] !== initialControllerB)
      #expect(pager.pages[mediaB.id]?.view.frame.width == 390)
    #endif
  }

  // MARK: - U03-02: Re-entering GalleryPlaybackModel.start during suspended seek

  @Test func u03_02_reenteringStartDuringSeekPreservesPlayIntentOrientationAndProgress()
    async throws
  {
    let video = Self.makeHLSVideoMedia("SYNTHETIC-u03-02-hls", durationSeconds: 120)
    let query = QueryIdentity(account: Self.owner.id, timeline: .home)
    let placement = MediaPlaybackPlacement(
      entry: EntryIdentity(query: query, entryID: "e-video"),
      child: "e-video",
      post: PostIdentity(postID: "SYNTHETIC-u03-02-post"))
    let scope = MediaPlaybackResumeScope(owner: Self.owner)
    let context = scope.context(placement)
    // Seed saved resume position at 30s (playing).
    _ = context.position(media: video, owner: Self.owner)
    context.save(
      MediaPlaybackPosition(seconds: 30, paused: false), media: video, owner: Self.owner)

    var createdSessions: [ControlledPlaybackSession] = []
    var orientationProbes = 0
    let model = GalleryPlaybackModel(
      makeSession: { _ in
        let session = ControlledPlaybackSession(suspendSeek: true)
        createdSessions.append(session)
        return session
      },
      acquireAudio: { ControlledGalleryAudioLease() },
      supportsPiP: { false },
      probeDisplayIsLandscape: { _ in
        orientationProbes += 1
        return true
      })

    let images = StubImageLoader()
    let env = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)

    let task1 = Task { @MainActor in
      await model.start(
        media: video, owner: Self.owner, images: images, quality: .auto,
        environment: env, context: context)
    }

    try await Self.waitUntil { !createdSessions.isEmpty }
    let session = try #require(createdSessions.first)
    await session.waitForSeekStart()
    #expect(session.seekRequests == [30])

    // Switch HLS quality on the same continuing stream while seek is still suspended.
    task1.cancel()
    let task2 = Task { @MainActor in
      await model.start(
        media: video, owner: Self.owner, images: images, quality: .high,
        environment: env, context: context)
    }
    await Task.yield()

    // Release seek: task2 must clear pendingResume, play ONCE, and probe orientation.
    session.resumeSeek()
    await task1.value
    await task2.value

    #expect(createdSessions.count == 1)
    #expect(session.updateCount == 1)
    #expect(session.playCount == 1)
    #expect(session.pauseCount == 0)
    #expect(orientationProbes == 1)
    #expect(model.displayIsLandscape == true)

    // Advance playback to 85s and leave page: must save 85s, NOT stale pendingResume (30s).
    session.position = 85
    model.leavePage()
    #expect(context.position(media: video, owner: Self.owner)?.seconds == 85)
  }

  @Test func u03_02_reenteringStartDuringPausedSeekAppliesPauseIntent() async throws {
    let video = Self.makeHLSVideoMedia("SYNTHETIC-u03-02-paused", durationSeconds: 120)
    let query = QueryIdentity(account: Self.owner.id, timeline: .home)
    let placement = MediaPlaybackPlacement(
      entry: EntryIdentity(query: query, entryID: "e-paused"),
      child: "e-paused",
      post: PostIdentity(postID: "SYNTHETIC-u03-02-paused-post"))
    let scope = MediaPlaybackResumeScope(owner: Self.owner)
    let context = scope.context(placement)
    _ = context.position(media: video, owner: Self.owner)
    context.save(
      MediaPlaybackPosition(seconds: 40, paused: true), media: video, owner: Self.owner)

    var createdSessions: [ControlledPlaybackSession] = []
    let model = GalleryPlaybackModel(
      makeSession: { _ in
        let session = ControlledPlaybackSession(suspendSeek: true)
        createdSessions.append(session)
        return session
      },
      acquireAudio: { ControlledGalleryAudioLease() },
      supportsPiP: { false },
      probeDisplayIsLandscape: { _ in false })

    let task1 = Task { @MainActor in
      await model.start(
        media: video, owner: Self.owner, images: StubImageLoader(), quality: .auto,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        context: context)
    }
    try await Self.waitUntil { !createdSessions.isEmpty }
    let session = try #require(createdSessions.first)
    await session.waitForSeekStart()

    task1.cancel()
    let task2 = Task { @MainActor in
      await model.start(
        media: video, owner: Self.owner, images: StubImageLoader(), quality: .standard,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        context: context)
    }
    await Task.yield()

    session.resumeSeek()
    await task1.value
    await task2.value

    #expect(createdSessions.count == 1)
    #expect(session.playCount == 0)
    #expect(session.pauseCount == 1)
    #expect(model.displayIsLandscape == false)
  }

  @Test func u03_02_stopDuringSeekNeverCallsPlayAfterSeekResumes() async throws {
    let video = Self.makeHLSVideoMedia("SYNTHETIC-u03-02-stop", durationSeconds: 120)
    let query = QueryIdentity(account: Self.owner.id, timeline: .home)
    let placement = MediaPlaybackPlacement(
      entry: EntryIdentity(query: query, entryID: "e-stop"),
      child: "e-stop",
      post: PostIdentity(postID: "SYNTHETIC-u03-02-stop-post"))
    let scope = MediaPlaybackResumeScope(owner: Self.owner)
    let context = scope.context(placement)
    _ = context.position(media: video, owner: Self.owner)
    context.save(
      MediaPlaybackPosition(seconds: 25, paused: false), media: video, owner: Self.owner)

    var createdSessions: [ControlledPlaybackSession] = []
    let model = GalleryPlaybackModel(
      makeSession: { _ in
        let session = ControlledPlaybackSession(suspendSeek: true)
        createdSessions.append(session)
        return session
      },
      acquireAudio: { ControlledGalleryAudioLease() },
      supportsPiP: { false },
      probeDisplayIsLandscape: { _ in true })

    let task = Task { @MainActor in
      await model.start(
        media: video, owner: Self.owner, images: StubImageLoader(), quality: .auto,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        context: context)
    }
    try await Self.waitUntil { !createdSessions.isEmpty }
    let session = try #require(createdSessions.first)
    await session.waitForSeekStart()

    model.stop()
    await task.value

    #expect(session.playCount == 0)
    #expect(session.pauseCount == 0)
    #expect(model.phase == .idle)
  }

  // MARK: - T06-28: TimelineProjector quoted post projection preserves every field

  @Test func t06_28_quotedPostProjectionComputesConsistentAuthorAndBody() async throws {
    let query = QueryIdentity(account: Self.owner.id, timeline: .home)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: Self.owner)
    let ticket = try await store.begin(.refresh, binding: binding)

    let quotedAuthorID = UserIdentity(userID: "SYNTHETIC-quoted-author")
    let avatarURL = try #require(URL(string: "https://pbs.twimg.com/profile_images/1/a.jpg"))
    var userPatch = UserPatch(id: quotedAuthorID, fetchedAt: Date())
    userPatch.name = .value("Quoted Author")
    userPatch.username = .value("quoted_author")
    userPatch.avatarURL = .value(avatarURL)
    userPatch.verified = .value(true)

    let relationshipPatch = RelationshipPatch(
      account: Self.owner.id,
      user: quotedAuthorID,
      fetchedAt: Date(),
      fields: [.following: .value(true)])

    let quotedID = PostIdentity(postID: "SYNTHETIC-quoted-1")
    var quotedPatch = PostPatch(id: quotedID)
    quotedPatch.author = .value(quotedAuthorID)
    quotedPatch.content = .value(
      .plain(
        TextDocument(
          rawText: "Quoted body text", textRevision: "r1", indexUnit: .utf16, entities: [])))

    let outerID = PostIdentity(postID: "SYNTHETIC-outer-1")
    var outerPatch = PostPatch(id: outerID)
    outerPatch.content = .value(
      .plain(
        TextDocument(rawText: "Outer post", textRevision: "r1", indexUnit: .utf16, entities: [])))
    outerPatch.quote = .value(.present(quotedID))

    var entities = EntityDelta()
    entities.users = [userPatch]
    entities.relationships = [relationshipPatch]
    entities.posts = [outerPatch, quotedPatch]

    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "entry-outer"),
      sortIndex: "1",
      content: .item(.post(.present(outerID), repost: nil)))
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([entry])], cursors: [:]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: Self.owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))

    let snapshot = try await store.snapshot(binding)
    let projector = TimelineProjector()
    let rows = try await projector.project(snapshot, filters: .empty)
    let row = try #require(rows.first)
    guard case .post(let post) = row.children.first?.content else {
      Issue.record("Expected projected post row")
      return
    }
    let quote = try #require(post.quote)
    #expect(quote.author == "Quoted Author")
    #expect(quote.username == "quoted_author")
    #expect(quote.authorAvatar == avatarURL)
    #expect(quote.authorVerified == true)
    #expect(quote.text.map { String($0.characters) } == "Quoted body text")
    #expect(quote.exportContent?.author?.name == "Quoted Author")
    #expect(quote.exportContent?.author?.followed == true)
    #expect(quote.exportContent?.text == quote.text)
    #expect(quote.textDocument?.rawText == "Quoted body text")
  }

  // MARK: - T01-35: KeywordTimelineProjection short-circuits non-detail timelines & detects detail replies

  @Test func t01_35_keywordProjectionShortCircuitsNonDetailAndTracksFilteredRepliesOnDetail()
    async throws
  {
    let store = TimelineStore()
    let homeQuery = QueryIdentity(account: Self.owner.id, timeline: .home)
    let homeBinding = try await store.bind(slotID: UUID(), query: homeQuery, account: Self.owner)
    let p1 = Self.makePost("p-keep", text: "Swift concurrency")
    let p2 = Self.makePost("p-drop", text: "Spoiler alert")
    let homeRows = [p1, p2].map { post in
      TimelineEntryRow(
        id: EntryIdentity(query: homeQuery, entryID: post.id!.postID),
        pinned: false,
        children: [TimelineChildRow(id: post.id!.postID, content: .post(post))],
        occurrences: [])
    }
    let homeSnapshot = try await store.snapshot(homeBinding)
    let homeMatcher = try KeywordFilterList(text: "spoiler").makeMatcher()
    let homeProjection = try KeywordTimelineProjection(
      homeRows, snapshot: homeSnapshot, feed: homeMatcher, replies: .empty)
    #expect(homeProjection.rows.map(\.id.entryID) == ["p-keep"])
    #expect(homeProjection.hasFilteredReplies == false)

    // Detail timeline: filtering a reply sets hasFilteredReplies == true.
    let focalID = PostIdentity(postID: "SYNTHETIC-focal")
    let replyID = PostIdentity(postID: "SYNTHETIC-reply")
    let detailQuery = QueryIdentity(
      account: Self.owner.id, timeline: .post, owner: focalID.postID)
    let detailBinding = try await store.bind(
      slotID: UUID(), query: detailQuery, account: Self.owner)
    let detailTicket = try await store.begin(.refresh, binding: detailBinding)
    let detailEntries = [
      TimelineEntry(
        id: EntryIdentity(query: detailQuery, entryID: "e-focal"),
        sortIndex: "2",
        content: .item(.post(.present(focalID), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: detailQuery, entryID: "e-reply"),
        sortIndex: "1",
        content: .item(.post(.present(replyID), repost: nil))),
    ]
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: detailQuery, direction: .refresh, instructions: [.add(detailEntries)], cursors: [:]
        ),
        issues: []),
      ticket: detailTicket,
      lease: RequestLease(
        credential: CredentialRef(
          account: Self.owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: detailTicket.generation))
    let detailSnapshot = try await store.snapshot(detailBinding)
    let detailRows = [
      TimelineEntryRow(
        id: EntryIdentity(query: detailQuery, entryID: "e-focal"),
        pinned: false,
        children: [
          TimelineChildRow(
            id: "e-focal", content: .post(Self.makePost(focalID.postID, text: "Focal")))
        ],
        occurrences: []),
      TimelineEntryRow(
        id: EntryIdentity(query: detailQuery, entryID: "e-reply"),
        pinned: false,
        children: [
          TimelineChildRow(
            id: "e-reply", content: .post(Self.makePost(replyID.postID, text: "Muted reply")))
        ],
        occurrences: []),
    ]
    let replyMatcher = try KeywordFilterList(text: "muted").makeMatcher()
    let detailProjection = try KeywordTimelineProjection(
      detailRows, snapshot: detailSnapshot, feed: .empty, replies: replyMatcher)
    #expect(detailProjection.rows.map(\.id.entryID) == ["e-focal"])
    #expect(detailProjection.hasFilteredReplies == true)
  }

  // MARK: - UIKit-Specific Regression Tests (iOS)

  #if canImport(UIKit)
    private static func makeHostedEnvironment(
      feedback: TimelineFeedbackModel? = nil
    ) -> TimelineHostedEnvironment {
      var env = EnvironmentValues()
      env.postActions.timelineFeedback = feedback
      return TimelineHostedEnvironment(
        from: env,
        rowState: TimelineRowStateStore(),
        pageVisible: true,
        inlinePlaybackEnabled: false,
        managedConversationRoot: nil,
        replyOrderToken: "relevant-false",
        dismissPage: {})
    }

    private static func makeDependencies(
      query: QueryIdentity,
      model: TimelinePageModel,
      images: any ImageLoading = StubImageLoader()
    ) -> TimelineHostedCellDependencies {
      TimelineHostedCellDependencies(
        query: query,
        account: Self.owner,
        model: model,
        renderingID: model.renderingID,
        images: images,
        mediaEnvironment: MediaEnvironment(
          isExpensive: false, isConstrained: false, isLowPower: false),
        zoomScope: ReadingZoomScope(owner: Self.owner),
        onReveal: { _ in },
        onOpenMedia: { _, _, _, _, _ in },
        onOpenPreheatedMedia: { _, _, _, _ in },
        onOpenPublishedReply: { _ in },
        onRetryRefresh: {},
        onLoadOlder: {},
        onLoadEarlierWindow: {},
        onLoadLaterWindow: {},
        onRecordStackDepth: { _ in })
    }

    // MARK: - T01-58: NativeMediaTileView lays out retryButton after async image load failure

    @Test func t01_58_nativeMediaTileLaysOutRetryButtonAfterAsyncImageFailure() async throws {
      let query = QueryIdentity(account: Self.owner.id, timeline: .home)
      let media = Self.makeImageMedia("SYNTHETIC-t01-58")
      let post = Self.makePost("SYNTHETIC-t01-58-post", media: [media])
      let loader = StubImageLoader(suspendLoad: true)
      let deps = Self.makeDependencies(query: query, model: TimelinePageModel(), images: loader)
      let env = Self.makeHostedEnvironment()

      let tile = NativeMediaTileView(frame: CGRect(x: 0, y: 0, width: 320, height: 220))
      tile.configure(
        .init(
          media: media,
          post: post,
          itemID: .row(.entry(EntryIdentity(query: query, entryID: "e-tile"))),
          columnWidth: 320,
          scale: 2,
          isCarouselCurrent: true,
          zoomIdentity: nil,
          zoomScope: nil,
          playbackContext: nil,
          dependencies: deps,
          environment: env,
          onOpenGallery: {},
          onOpenAltDescription: { _, _ in },
          onOpenPost: { _ in },
          onSaveMedia: { _, _ in },
          onDecodedAspectRatioChanged: {}))
      tile.layoutIfNeeded()
      #expect(tile.retryButton.isHidden == true)
      #expect(tile.retryButton.frame == .zero)

      await loader.waitForLoadStart()
      await loader.failPendingLoad()

      try await Self.waitUntil { !tile.retryButton.isHidden }
      tile.layoutIfNeeded()
      #expect(tile.retryButton.frame.width >= ReadingStyle.minimumTap)
      #expect(tile.retryButton.frame.height >= ReadingStyle.minimumTap)
      #expect(tile.bounds.contains(tile.retryButton.frame))
    }

    // MARK: - T02-08: Truncated NativePostTextView exposes Show more VoiceOver custom action

    @Test func t02_08_truncatedNativePostTextExposesShowMoreAccessibilityCustomAction() throws {
      let longText = Array(repeating: "Swift concurrency native reading row text.", count: 20)
        .joined(separator: " ")
      let linkURL = try #require(URL(string: "https://example.com/post"))
      var attributed = AttributedString(longText + " ")
      var linkPart = AttributedString("example.com")
      linkPart.link = linkURL
      attributed.append(linkPart)

      let (plain, runs) = PostTextAttributedStringBuilder.extract(attributed)
      let truncatedKey = PostTextLayoutKey(
        plainText: plain,
        runs: runs,
        width: 240,
        fontSize: 16,
        lineSpacing: 3,
        lineLimit: 3,
        defaultRightToLeft: false,
        tailMetrics: PostBodyTail.Metrics(link: 80, ellipsis: 14, gap: 4))
      let truncatedLayout = PostTextLayout(key: truncatedKey)
      #expect(truncatedLayout.isTruncated == true)
      #expect(truncatedLayout.tailPlacement != nil)

      var expandCount = 0
      let view = NativePostTextView(
        frame: CGRect(x: 0, y: 0, width: 240, height: truncatedLayout.height))
      view.configure(
        layout: truncatedLayout,
        inkColor: .label,
        linkColor: .tintColor,
        tint: .accentColor,
        accessibilityIdentifier: "post-text",
        showMoreTitle: "Show more",
        showMoreIdentifier: "post-expand",
        onExpand: { expandCount += 1 },
        onOpenURL: { _ in })

      let actions = try #require(view.accessibilityCustomActions)
      let showMore = try #require(actions.first { $0.name == "Show more" })
      let handled = showMore.actionHandler?(showMore) ?? false
      #expect(handled == true)
      #expect(expandCount == 1)

      // Once expanded (not truncated), the Show more custom action is removed.
      let fullKey = PostTextLayoutKey(
        plainText: plain,
        runs: runs,
        width: 240,
        fontSize: 16,
        lineSpacing: 3,
        lineLimit: nil,
        defaultRightToLeft: false,
        tailMetrics: nil)
      let fullLayout = PostTextLayout(key: fullKey)
      #expect(fullLayout.isTruncated == false)
      view.configure(
        layout: fullLayout,
        inkColor: .label,
        linkColor: .tintColor,
        tint: .accentColor,
        accessibilityIdentifier: "post-text",
        showMoreTitle: nil,
        showMoreIdentifier: nil,
        onExpand: nil,
        onOpenURL: { _ in })
      #expect(view.accessibilityCustomActions?.contains { $0.name == "Show more" } != true)
    }

    // MARK: - T03-54: Native ALT sheet host must not leak via retain cycle

    @Test func t03_54_mediaDescriptionHostDeallocatesWithoutRetainCycle() {
      let env = Self.makeHostedEnvironment()
      weak var weakHost: UIHostingController<AnyView>?
      do {
        let host = TimelineCollectionViewController.makeMediaDescriptionHost(
          description: "Synthetic alt text description",
          isImage: true,
          environment: env)
        weakHost = host
        #expect(weakHost != nil)
      }
      #expect(weakHost == nil)
    }

    // MARK: - T05-60: Native post cell reads live feedback generation after refresh

    @Test func t05_60_nativePostCellUsesLiveFeedbackGenerationAfterRefresh() async throws {
      let query = QueryIdentity(account: Self.owner.id, timeline: .home, sort: "ranked")
      let store = TimelineStore()
      let binding = try await store.bind(slotID: UUID(), query: query, account: Self.owner)
      let entryID = EntryIdentity(query: query, entryID: "entry-rec-1")
      let postID = PostIdentity(postID: "SYNTHETIC-t05-60-post")

      let action = TimelineFeedback.Action(
        id: "not-interested",
        type: "DontLike",
        prompt: "Not interested in this post",
        confirmation: "Thanks",
        childKeys: [],
        hasUndo: true,
        encodedFeedbackRequest: "encoded-req",
        percentEncodedQuery: "feedback_type=DontLike")
      let tree = TimelineFeedback(roots: [action.id], actions: [action.id: action])

      var stateGen1 = TimelineState(query: query)
      stateGen1.generation = 1
      stateGen1.entries = [
        TimelineEntry(
          id: entryID,
          sortIndex: "1",
          content: .item(.post(.present(postID), repost: nil)),
          feedback: tree)
      ]

      let model = TimelinePageModel()
      model.binding = binding
      model.updateFeedbackIndex(stateGen1, query: query)

      let feedbackModel = TimelineFeedbackModel(source: StubFeedbackService(), owner: Self.owner)
      let env = Self.makeHostedEnvironment(feedback: feedbackModel)
      let deps = Self.makeDependencies(query: query, model: model)
      let controller = TimelineCollectionViewController()

      let post = Self.makePost(postID.postID, text: "Recommended post")
      let row = TimelineEntryRow(
        id: entryID,
        pinned: false,
        children: [TimelineChildRow(id: entryID.entryID, content: .post(post))],
        occurrences: [OccurrenceIdentity(entry: entryID, post: postID, sortIndex: "1")])
      let payload = TimelineListItemContent.RowPayload(
        row: row, version: UUID(), focused: false, revealedPosts: [], loads: [:],
        readStartedAt: nil, canReadEarlier: false, windowLoading: false)

      let cell = TimelineNativePostCell(frame: CGRect(x: 0, y: 0, width: 390, height: 140))
      cell.configure(
        itemID: .row(.entry(entryID)),
        payload: payload,
        dependencies: deps,
        environment: env,
        controller: controller)

      func feedbackPositions(in nodes: [PostMenuNode]) -> [FeedbackPosition] {
        var result: [FeedbackPosition] = []
        for node in nodes {
          switch node {
          case .item(let item):
            if case .feedback(let pos, _) = item.action { result.append(pos) }
          case .compactPalette(let items):
            for item in items {
              if case .feedback(let pos, _) = item.action { result.append(pos) }
            }
          case .submenu(_, _, _, _, let children), .section(_, let children):
            result.append(contentsOf: feedbackPositions(in: children))
          case .infoText, .divider:
            break
          }
        }
        return result
      }

      let gen1Menu = cell.buildLiveMenuBundle(sourceView: cell.contentView)
      #expect(feedbackPositions(in: gen1Menu.nodes).map(\.generation) == [1])

      // Simulate a refresh bumping state.generation to 2 while keeping this row unchanged
      // (cell is NOT reconfigured).
      var stateGen2 = stateGen1
      stateGen2.generation = 2
      model.updateFeedbackIndexGeneration(stateGen2, query: query)

      let gen2Menu = cell.buildLiveMenuBundle(sourceView: cell.contentView)
      #expect(feedbackPositions(in: gen2Menu.nodes).map(\.generation) == [2])

      cell.applyObservableProperties(allowHeightInvalidation: false, initialConfigure: false)
      #expect(cell.feedbackContext?.position.generation == 2)
    }
  #endif
}
