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

@MainActor @Observable private final class PageBarHostState {
  var selected: QueryIdentity
  var visited: [QueryIdentity]
  var segmentsFrame: CGRect?
  init(selected: QueryIdentity) {
    self.selected = selected
    visited = [selected]
  }
  func select(_ query: QueryIdentity) {
    selected = query
    if !visited.contains(query) { visited.append(query) }
  }
}

/// Pages stacked under `pageSegments`, as Notifications, search results and Communities are.
@MainActor private struct PageBarHostView: View {
  let state: PageBarHostState
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      ZStack {
        ForEach(state.visited, id: \.self) { query in
          TimelinePageView(
            query: query, account: account, reader: reader, images: NoImageLoader(),
            environment: MediaEnvironment(
              isExpensive: false, isConstrained: false, isLowPower: false)
          )
          .ownsNavigationChrome(false)
          .environment(\.timelinePageVisible, state.selected == query)
          .opacity(state.selected == query ? 1 : 0)
          .allowsHitTesting(state.selected == query)
        }
      }
      .pageSegments {
        Text(verbatim: "Segments")
          .frame(maxWidth: .infinity, minHeight: 32)
          .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
            state.segmentsFrame = $0
          }
      }
      .navigationTitle("Pages")
      .navigationBarTitleDisplayMode(.inline)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .timelineTestEnvironment(account: account.id)
    .environment(\.timelineOverlayPresented, false)
  }
}

/// One timeline whose section controls lead the list, as Explore's section menu, Discover
/// people's tabs and a news story's tabs are.
@MainActor private struct SectionControlsHostView: View {
  let query: QueryIdentity
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: query, account: account, reader: reader, images: NoImageLoader(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
      // Plain text, as Explore's menu label: nothing of its own behind it.
      .sectionControls {
        Text(verbatim: "Section").frame(maxWidth: .infinity, minHeight: 44)
      }
      .ownsNavigationChrome(false)
      .environment(\.timelinePageVisible, true)
      .navigationTitle("Sections")
      .navigationBarTitleDisplayMode(.inline)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .timelineTestEnvironment(account: account.id)
    .environment(\.timelineOverlayPresented, false)
  }
}

@Suite(.serialized)
@MainActor
struct PageBarInsetTests {
  private let owner = AccountRef(id: AccountID(userID: "page-bar-inset"), sessionGeneration: 1)

  private func makePosts(query: QueryIdentity, prefix: String, count: Int)
    -> ([TimelineEntry], EntityDelta)
  {
    let authorID = UserIdentity(userID: "author-\(prefix)")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author \(prefix)")
    author.username = .value("author_\(prefix)")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in 0..<count {
      let postID = PostIdentity(postID: "\(prefix)-post-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 - Double(index * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "[\(prefix) #\(index)] "
              + String(repeating: "A line of text under the segments. ", count: 6),
            textRevision: "rev-1", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(prefix)-\(index)"),
          sortIndex: String(200_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  /// The first row's top in window coordinates.
  private func firstRowTop(of controller: TimelineCollectionViewController, in window: UIWindow)
    -> CGFloat?
  {
    let collection = controller.collectionView
    collection.layoutIfNeeded()
    guard collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) > 0,
      let attributes = collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))
    else { return nil }
    return collection.convert(attributes.frame, to: window).minY
  }

  @Test(.timeLimit(.minutes(1)))
  func firstRowStartsBelowPageSegmentsForLongShortAndSwitchedPages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let long = QueryIdentity(account: owner.id, timeline: .search, child: "top", filter: "bars")
    let short = QueryIdentity(
      account: owner.id, timeline: .search, child: "latest", filter: "bars")
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedTimelineSource([
        long: makePosts(query: long, prefix: "long", count: 14),
        short: makePosts(query: short, prefix: "short", count: 1),
      ]))
    let prefs = try await makeTestPreferences()
    let state = PageBarHostState(selected: long)

    let (window, previous) = try makeTestWindow()
    let host = UIHostingController(
      rootView: PageBarHostView(
        state: state, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { restoreTestWindow(window, previous: previous) }

    func controller(_ query: QueryIdentity) -> TimelineCollectionViewController? {
      controllers(in: host).first { $0.currentInput?.query == query }
    }
    /// The bar's bottom edge: the segments plus the bar's own padding under them.
    func barBottom() -> CGFloat? {
      state.segmentsFrame.map { $0.maxY + ReadingStyle.componentSpacing }
    }

    // A first visit to a page with more rows than fit: its first row is wholly under the bar.
    try await waitForNativeFrame {
      guard let c = controller(long), let top = firstRowTop(of: c, in: window),
        let bottom = barBottom()
      else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && top >= bottom - 0.5
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let longController = try #require(controller(long))
    let longTop = try #require(firstRowTop(of: longController, in: window))
    #expect(longTop >= (barBottom() ?? .infinity) - 0.5)
    #expect(longController.collectionView.adjustedContentInset.top >= (barBottom() ?? 0) - 0.5)

    // Switching to a page whose one row is shorter than the viewport: it starts there too.
    state.select(short)
    try await waitForNativeFrame {
      guard let c = controller(short), let top = firstRowTop(of: c, in: window),
        let bottom = barBottom()
      else { return false }
      return (c.currentInput?.rows.count ?? 0) == 1 && top >= bottom - 0.5
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let shortController = try #require(controller(short))
    #expect(try #require(firstRowTop(of: shortController, in: window)) >= barBottom()! - 0.5)

    // Back to the first page: still at its top, under the bar.
    state.select(long)
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(try #require(firstRowTop(of: longController, in: window)) >= barBottom()! - 0.5)
  }

  /// Leading section controls sit in the list above the first row. Reading the page again at its
  /// top once anchored the first row at the visible top, scrolling the controls' slot away, so
  /// the pinned controls covered the first row (Explore, 2026-12-19 walk-through).
  @Test(.timeLimit(.minutes(1)))
  func leadingSectionControlsStayAboveFirstRowAfterReadingAgainAtTop() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .explore)
    // Read again, the first row is gone and the rest come back after a new one, as Explore's
    // trends do.
    let first = makePosts(query: query, prefix: "sec", count: 14)
    let fresh = makePosts(query: query, prefix: "new", count: 1)
    var again = fresh
    again.0 += first.0.dropFirst()
    again.1.posts += first.1.posts.dropFirst()
    again.1.users += first.1.users
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SequencedTimelineSource([first, again]))
    let prefs = try await makeTestPreferences()

    let (window, previous) = try makeTestWindow()
    let host = UIHostingController(
      rootView: SectionControlsHostView(
        query: query, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { restoreTestWindow(window, previous: previous) }

    func controller() -> TimelineCollectionViewController? {
      controllers(in: host).first { $0.currentInput?.query == query }
    }
    /// How far the list is scrolled past its top.
    func scrolled(_ c: TimelineCollectionViewController) -> CGFloat {
      c.collectionView.layoutIfNeeded()
      return c.collectionView.contentOffset.y + c.collectionView.adjustedContentInset.top
    }
    /// The first row's top in the list, under the controls' slot.
    func firstRowMinY(_ c: TimelineCollectionViewController) -> CGFloat? {
      c.collectionView.layoutIfNeeded()
      guard c.collectionView.numberOfSections > 0, c.collectionView.numberOfItems(inSection: 0) > 0
      else { return nil }
      return c.collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame
        .minY
    }

    try await waitForNativeFrame {
      guard let c = controller(), (c.currentInput?.rows.count ?? 0) >= 10 else { return false }
      return c.layout.engine.hasStickySectionControls
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let c = try #require(controller())
    let slot = c.layout.engine.stickyHeight
    #expect(slot >= 44)
    #expect(try #require(firstRowMinY(c)) >= slot - 0.5)
    #expect(abs(scrolled(c)) <= 0.5)
    #expect(!c.layout.isStickyPinned())

    // Read again at the top, as Explore does each time it opens: still at the top, with the
    // controls above the new first row rather than pinned over an old row further down.
    let model = try #require(c.currentInput?.model)
    await model.refresh()
    try await waitForNativeFrame {
      c.currentInput?.rows.first?.id.entryID == "entry-new-0"
    }
    for _ in 0..<6 { try await nextNativeFrame() }
    #expect(abs(scrolled(c)) <= 0.5)
    #expect(!c.layout.isStickyPinned())
    #expect(try #require(firstRowMinY(c)) >= slot - 0.5)
  }
}
