import CoreGraphics
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

/// An empty page whose section controls lead the list, as a profile tab or a community
/// segment with nothing in it: the empty state's estimated height reads the controls' height
/// while the layout engine rebuilds, which once trapped on exclusive access.
@MainActor private struct EmptyControlsHostView: View {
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
      .sectionControls {
        Text(verbatim: "Controls").frame(maxWidth: .infinity, minHeight: 32)
      }
      .ownsNavigationChrome(false)
      .environment(\.timelinePageVisible, true)
      .navigationTitle("Empty")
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
struct EmptyStateSectionControlsTests {
  private let owner = AccountRef(id: AccountID(userID: "empty-controls"), sessionGeneration: 1)

  @Test(.timeLimit(.minutes(1)))
  func emptyPageUnderLeadingSectionControlsLaysOut() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .search, child: "top", filter: "none")
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedTimelineSource([query: ([], EntityDelta())]))
    let prefs = try await makeTestPreferences()

    let (window, previous) = try makeTestWindow()
    let host = UIHostingController(
      rootView: EmptyControlsHostView(
        query: query, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { restoreTestWindow(window, previous: previous) }

    try await waitForNativeFrame {
      controllers(in: host).contains { $0.appliedItems.contains(.emptyState) }
    }
    let controller = try #require(controllers(in: host).first)
    controller.collectionView.layoutIfNeeded()
    let index = try #require(controller.appliedItems.firstIndex(of: .emptyState))
    let attributes = try #require(
      controller.collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0)))
    #expect(attributes.frame.height >= 200)
  }
}
