import Foundation
import RoostDomain
import RoostIdentity

/// Cell rendering path chosen for a single timeline list item.
nonisolated enum TimelineCellKind: Equatable, Sendable {
  case nativePost
  case hosted
}

/// UIKit-free classifier deciding whether a `TimelineEntryRow` uses the native `UICollectionViewCell`
/// or stays on `UIHostingConfiguration`.
///
/// An item's classification is purely a function of its current row snapshot, page context, and
/// display/feedback state; when any input flips (for example submitting For You feedback, switching
/// to accessibility text sizes, or a post becoming unavailable), the controller switches the cell
/// class cleanly without carrying stale state or jumping position.
nonisolated enum TimelineNativeRowEligibility {
  static func classify(
    row: TimelineEntryRow,
    query: QueryIdentity,
    section: TimelineRowSection = .full,
    mediaGrid: Bool = false,
    showsWindowGaps: Bool = true,
    revealedPosts: Set<String> = [],
    isAccessibilitySize: Bool = false,
    editHistoryAvailable: Bool = false,
    hasActiveFeedbackControls: Bool = false
  ) -> TimelineCellKind {
    if isAccessibilitySize { return .hosted }
    if section != .full { return .hosted }
    if mediaGrid { return .hosted }
    guard row.children.count == 1, let child = row.children.first else { return .hosted }
    if row.moduleTitle != nil || (row.connectsPeople == true && query.timeline != .connectPeople) {
      return .hosted
    }
    if showsWindowGaps && !row.windowGaps.isEmpty { return .hosted }
    guard case .post(let post) = child.content else { return .hosted }
    if !post.available || post.readOnlyHistory { return .hosted }
    if query.timeline == .post && post.id?.postID == query.owner { return .hosted }
    if post.filtered != nil, let id = post.id, !revealedPosts.contains(id.postID) {
      return .hosted
    }
    if post.article != nil || post.disclosure != nil { return .hosted }
    if editHistoryAvailable && post.editHistory?.versions.last != nil { return .hosted }
    if hasActiveFeedbackControls { return .hosted }
    if let card = post.card,
      card.kind == .poll || card.kind == .audioSpace || card.kind == .broadcast
    {
      return .hosted
    }
    if post.media.contains(where: { ($0.taggedUsers?.isEmpty == false) || $0.sourceVideo != nil }) {
      return .hosted
    }
    return .nativePost
  }
}
