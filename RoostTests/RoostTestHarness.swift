import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI
import Testing
import UIKit

@testable import RoostPersistence
@testable import RoostUI

@MainActor func makeTestWindow() throws -> (window: UIWindow, previous: UIWindow?) {
  let scene = try #require(
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
  let previous = scene.keyWindow
  return (UIWindow(windowScene: scene), previous)
}

@MainActor func restoreTestWindow(_ window: UIWindow, previous: UIWindow?) {
  window.isHidden = true
  window.rootViewController = nil
  previous?.makeKey()
}

@MainActor func controllers(in root: UIViewController) -> [TimelineCollectionViewController] {
  var found: [TimelineCollectionViewController] = []
  if let controller = root as? TimelineCollectionViewController { found.append(controller) }
  for child in root.children { found.append(contentsOf: controllers(in: child)) }
  return found
}

@MainActor func textView(in view: UIView) -> UITextView? {
  if let textView = view as? UITextView { return textView }
  for subview in view.subviews {
    if let found = textView(in: subview) { return found }
  }
  return nil
}

func removeCacheRoot(_ root: URL) {
  RoostCacheDatabase.close(root: root)
  try? FileManager.default.removeItem(at: root)
}

@MainActor func makeTestPreferences() async throws -> PreferencesModel {
  let persistence = try await PersistenceActor.open(inMemory: true)
  let preferences = PreferencesModel(store: PreferenceStore(persistence: persistence))
  await preferences.loadDevice()
  return preferences
}

func makeTimelineDelivery(
  for ticket: TimelineLoadTicket,
  _ pair: ([TimelineEntry], EntityDelta),
  receivedAt: Date = Date()
) -> TimelineReadDelivery {
  let batch = NormalizedBatch(
    entities: pair.1,
    patch: TimelinePatch(
      query: ticket.binding.query, direction: ticket.direction,
      instructions: [.clear, .add(pair.0)]),
    issues: [])
  let lease = RequestLease(
    credential: CredentialRef(
      account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
    queryGeneration: ticket.generation)
  return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: receivedAt)
}

actor NoImageLoader: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

actor ScriptedTimelineSource: TimelineDataSource {
  private let fixtures: [QueryIdentity: ([TimelineEntry], EntityDelta)]

  init(_ fixtures: [QueryIdentity: ([TimelineEntry], EntityDelta)]) {
    self.fixtures = fixtures
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    makeTimelineDelivery(for: ticket, fixtures[ticket.binding.query] ?? ([], EntityDelta()))
  }

  func validate(_ lease: RequestLease) {}
}

/// Answers each read with the next of its pages, then keeps answering the last.
actor SequencedTimelineSource: TimelineDataSource {
  private var pages: [([TimelineEntry], EntityDelta)]

  init(_ pages: [([TimelineEntry], EntityDelta)]) {
    self.pages = pages
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let pair = pages.count > 1 ? pages.removeFirst() : pages.first ?? ([], EntityDelta())
    return makeTimelineDelivery(for: ticket, pair)
  }

  func validate(_ lease: RequestLease) {}
}

extension View {
  @MainActor func timelineTestEnvironment(account: AccountID) -> some View {
    environment(
      \.timelineFilters,
      TimelineFilters(account: account, revision: 1, rules: .empty, settled: true)
    )
    .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
    .environment(\.scenePhase, .active)
  }
}
