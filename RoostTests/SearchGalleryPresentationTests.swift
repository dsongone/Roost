import CoreGraphics
import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

@MainActor
@Observable
private final class SearchGalleryHostState {
  var text = "cats"
  var searchPresented = false
  let query: QueryIdentity
  let account: AccountRef
  let operations: MediaOperations

  init(query: QueryIdentity, account: AccountRef) {
    self.query = query
    self.account = account
    self.operations = MediaOperations(owner: account)
  }
}

@MainActor
private struct SearchGalleryHostView: View {
  @Bindable var state: SearchGalleryHostState
  let reader: TimelineReader
  let model: TimelinePageModel
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: state.query,
        account: state.account,
        reader: reader,
        images: NoImageLoader(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .searchable(text: $state.text, isPresented: $state.searchPresented, prompt: "Search")
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
      $0.mediaOperations = state.operations
    }
    .timelineTestEnvironment(account: state.account.id)
    .environment(\.timelinePageVisible, true)
    .environment(\.timelineOverlayPresented, false)
  }
}

@Suite(.serialized)
@MainActor
struct SearchGalleryPresentationTests {
  private let owner = AccountRef(
    id: AccountID(userID: "search-gallery-reader"), sessionGeneration: 1)

  private func findCollectionController(in root: UIViewController)
    -> TimelineCollectionViewController?
  {
    if let controller = root as? TimelineCollectionViewController { return controller }
    for child in root.children {
      if let found = findCollectionController(in: child) { return found }
    }
    return nil
  }

  private func makeFixture(query: QueryIdentity) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "author-1")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author One")
    author.username = .value("author1")
    let postID = PostIdentity(postID: "p-1")
    let entryID = EntryIdentity(query: query, entryID: "entry-p-1")
    let photo = Media(
      id: .remote("photo-1"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/search-gallery-1.png"),
      alt: "Photo 1", width: 1200, height: 900, durationMilliseconds: nil, variants: [])
    var patch = PostPatch(id: postID)
    patch.author = .value(authorID)
    patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000))
    patch.content = .value(
      .plain(TextDocument(rawText: "Search result", textRevision: "rev-1", indexUnit: .utf16)))
    patch.media = .value([photo])
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = [patch]
    let entry = TimelineEntry(
      id: entryID, sortIndex: "1000", content: .item(.post(.present(postID), repost: nil)))
    return ([entry], delta)
  }

  private func openFirstMedia(in controller: TimelineCollectionViewController) throws {
    let input = try #require(controller.currentInput)
    let row = try #require(input.rows.first)
    let child = try #require(row.children.first)
    guard case .post(let post) = child.content, let postID = post.id else {
      Issue.record("Missing post in first row")
      return
    }
    let media = try #require(post.readingMedia.first)
    let placement = MediaPlaybackPlacement(entry: row.id, child: child.id, post: postID)
    input.dependencies.onOpenMedia(post, media, nil, placement, false)
  }

  private func withMountedGallery(
    _ check:
      @MainActor (TimelineCollectionViewController, SearchGalleryHostState) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .search, child: "image", filter: "cats")
    let (entries, delta) = makeFixture(query: query)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SequencedTimelineSource([(entries, delta)]))
    let model = TimelinePageModel()
    let prefs = try await makeTestPreferences()
    let state = SearchGalleryHostState(query: query, account: owner)
    let (window, previous) = try makeTestWindow()
    let host = UIHostingController(
      rootView: SearchGalleryHostView(
        state: state, reader: reader, model: model, preferences: prefs, pool: InlinePlaybackPool()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      restoreTestWindow(window, previous: previous)
    }

    try await waitForNativeFrame {
      guard let c = findCollectionController(in: host) else { return false }
      return !(c.currentInput?.rows.isEmpty ?? true)
    }
    let controller = try #require(findCollectionController(in: host))
    try await check(controller, state)
  }

  @Test(.timeLimit(.minutes(1)))
  func openingMediaWhileSearchControllerIsActivePresentsImmediatelyAndRestoresPlayback()
    async throws
  {
    try await withMountedGallery { controller, state in
      // Activate search controller (simulating search bar presented while viewing results).
      state.searchPresented = true
      try await waitForNativeFrame {
        guard let sc = controller.presentedViewController as? UISearchController else {
          return false
        }
        return !sc.isBeingPresented && sc.transitionCoordinator == nil
          && controller.transitionCoordinator == nil
      }

      try openFirstMedia(in: controller)
      try await waitForNativeFrame {
        controller.presentedGalleryController != nil || controller.currentInput?.galleryItem == nil
      }

      #expect(controller.presentedGalleryController != nil)
      #expect(controller.presentedGalleryController?.presentingViewController != nil)

      // Dismiss gallery and verify inline playback is re-enabled and search text preserved.
      let gallery = try #require(controller.presentedGalleryController)
      gallery.bridge.onRequestDismiss?()
      try await waitForNativeFrame {
        controller.presentedGalleryController == nil
          && controller.currentInput?.galleryItem == nil
          && controller.currentInput?.environment.inlinePlaybackEnabled == true
      }
      #expect(state.text == "cats")

      // Dismissing search keeps the submitted query text intact and does not reopen the gallery.
      state.searchPresented = false
      try await waitForNativeFrame { controller.presentedViewController == nil }
      #expect(state.text == "cats")
      #expect(controller.presentedGalleryController == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func blockedGalleryByNonSearchModalClearsPendingItemAndDoesNotPopUpLate() async throws {
    try await withMountedGallery { controller, _ in
      let blocker = UIViewController()
      controller.present(blocker, animated: false)
      try await waitForNativeFrame { controller.presentedViewController === blocker }

      try openFirstMedia(in: controller)
      try await waitForNativeFrame {
        controller.currentInput?.galleryItem == nil
          && controller.currentInput?.environment.inlinePlaybackEnabled == true
      }
      #expect(controller.presentedGalleryController == nil)

      // Dismissing the unrelated modal must NOT pop up the old gallery.
      blocker.dismiss(animated: false)
      for _ in 0..<10 { try await nextNativeFrame() }
      #expect(controller.presentedGalleryController == nil)
      #expect(controller.currentInput?.galleryItem == nil)
    }
  }
}
