import Foundation
import RoostDomain
package import RoostIdentity
import SwiftUI

/// The post a post page's reply bar answers: the focused post, once it is known to be there, to
/// be by someone with a handle, and to take a reply from this page.
nonisolated struct PostReplyTarget: Equatable, Sendable {
  let post: PostIdentity
  /// The author's handle, without the @.
  let handle: String
  let context: ComposeContext

  /// Resolves the focal post row from a post page's projected rows (by `focalEntry` and
  /// `focalChildID`), or from a preheated placeholder ONLY while rows have not loaded yet
  /// (`rows.isEmpty`) AND filters are settled AND the preheated post is neither filtered nor
  /// matched by active filter rules. Matches `TimelineRowView.postChildView` visibility so
  /// filtered posts never leak handles or unrevealed body text into the reply bar or composer.
  @MainActor
  package static func focalPost(
    query: QueryIdentity,
    account: AccountRef,
    rows: [TimelineEntryRow],
    focalEntry: EntryIdentity?,
    rowIndices: [EntryIdentity: Int],
    preheated: PostRowModel?,
    filters: TimelineFilters,
    revealed: Set<String>
  ) -> PostRowModel? {
    guard query.timeline == .post, let focalPostID = query.owner, filters.settled else {
      return nil
    }
    var candidate: PostRowModel?
    if !rows.isEmpty {
      guard let focalEntry, let rowIndex = rowIndices[focalEntry],
        rows.indices.contains(rowIndex)
      else { return nil }
      let row = rows[rowIndex]
      let child: TimelineChildRow?
      if let focalChildID = row.focalChildID {
        child = row.children.first { $0.id == focalChildID }
      } else {
        child = row.children.first {
          if case .post(let post) = $0.content {
            return post.id?.postID == focalPostID && post.owner == account && !post.isRepost
          }
          return false
        }
      }
      guard let child, case .post(let post) = child.content,
        post.id?.postID == focalPostID, post.owner == account, !post.isRepost
      else { return nil }
      candidate = post
    } else if let preheated,
      preheated.owner == account,
      preheated.id?.postID == focalPostID,
      !preheated.isRepost
    {
      if matchesActiveFilters(preheated, filters: filters) {
        return nil
      }
      candidate = preheated
    }
    guard var post = candidate else { return nil }
    if post.filtered != nil {
      guard let id = post.id, revealed.contains(id.postID) else { return nil }
      // Confirmed revealed on this page; clear the local copy's filter notice so downstream
      // `PostReplyTarget.resolve(_:canCompose:)` admits it without weakening unrevealed checks.
      post.filtered = nil
    }
    return post
  }

  /// Mirrors `TimelineProjector` and `HardLaborTimelineProjection` filter checks so a preheated
  /// focal post can never bypass active filter rules before full projection completes.
  @MainActor
  private static func matchesActiveFilters(
    _ post: PostRowModel, filters: TimelineFilters
  ) -> Bool {
    if post.filtered != nil { return true }
    if !filters.rules.isEmpty {
      let subjects = [
        FilterSubject(
          text: post.text.map { String($0.characters) },
          authorName: post.author?.name,
          authorHandle: post.author?.username),
        post.quote.flatMap { quote in
          quote.available
            ? FilterSubject(
              text: quote.text.map { String($0.characters) }, authorName: quote.author)
            : nil
        },
      ].compactMap { $0 }
      if subjects.contains(where: { filters.rules.decision($0) != nil }) {
        return true
      }
    }
    if !filters.hardLabor.isEmpty {
      if filters.hardLabor.matches(post.author?.username) {
        return true
      }
      if let reposter = post.repostedBy, reposter.hasPrefix("@"),
        filters.hardLabor.matches(reposter)
      {
        return true
      }
    }
    return false
  }

  /// Nil while the focused post is unknown or still loading without its author, when it is
  /// unavailable or deleted, filtered without being revealed on this page, an earlier version,
  /// closed to replies by X, or when the page cannot open the editor. Beyond that, who may reply
  /// is X's to say when the reply is sent, as for the reply button: the bar is there exactly when the focused post's reply
  /// button opens the editor.
  static func resolve(
    _ post: PostRowModel?, canCompose: Bool, revealed: Set<String> = []
  ) -> PostReplyTarget? {
    guard canCompose, let post, let id = post.id, post.available, !post.deletedByYou,
      !post.readOnlyHistory, !post.isLimited(.reply),
      post.filtered == nil || revealed.contains(id.postID),
      let handle = post.author?.username, !handle.isEmpty
    else { return nil }
    return PostReplyTarget(post: id, handle: handle, context: ComposeContext(post))
  }
}

extension TimelinePageView {
  /// The focused post of a post page as its row shows it, or as the timeline that opened the
  /// page showed it while the page loads (when permitted by active filters and page reveals).
  var focalPostRow: PostRowModel? {
    PostReplyTarget.focalPost(
      query: query, account: account, rows: rows, focalEntry: model.focalEntry,
      rowIndices: model.rowIndices, preheated: preheatedDisplay.post,
      filters: filters, revealed: revealed)
  }
}

/// A post page's way to reply without finding the reply button: a glass capsule fixed over the
/// page's bottom edge with the account's picture and "Reply to @handle…". It opens the same
/// editor as the reply button (drafts, checks and confirmation included), as a sheet. It is a
/// `safeAreaBar`, so it comes and goes with the page as it is pushed or popped, and the list
/// keeps its last reply clear of it (`pageStatusBars`). The tab's bottom notice floats above it
/// (`BottomBarClearance`).
struct PostReplyBarHost: ViewModifier {
  /// A post page; every other timeline page keeps its bottom edge as it is.
  let enabled: Bool
  /// The focused post (`focalPostRow`).
  let post: PostRowModel?
  let account: AccountRef
  @Environment(\.postActions.compose) private var compose
  @Environment(\.postContext.bottomBarClearance) private var clearance
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var token = UUID()
  @State private var height: CGFloat = 0
  @State private var shown = false

  func body(content: Content) -> some View {
    if enabled {
      bar(content)
    } else {
      content
    }
  }

  private func bar(_ content: Content) -> some View {
    let target = PostReplyTarget.resolve(post, canCompose: compose != nil)
    return
      content
      .pageStatusBars(edge: .bottom) {
        ZStack {
          if let target {
            PostReplyBar(target: target, account: account)
              .transition(ReadingStyle.glassArrival(from: .bottom, reduced: reduceMotion))
          }
        }
        // The bar slides in once the focused post is known and out if it goes; a page that
        // opens with the post already known shows it from its first frame.
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: target?.post)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
      }
      .onAppear {
        shown = true
        claim()
      }
      .onDisappear {
        shown = false
        clearance?.release(token)
      }
      .onChange(of: height) { claim() }
  }

  private func claim() {
    guard shown, let clearance else { return }
    if height > 0.5 {
      clearance.claim(token, height: height)
    } else {
      clearance.release(token)
    }
  }
}

#if canImport(UIKit)
  struct PostReplyBar: View {
    let target: PostReplyTarget
    let account: AccountRef
    @Environment(\.postActions.compose) private var compose
    @Environment(\.readingAccount.composerAccount) private var composerAccount
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
      Button {
        compose?.open(.reply(target.post), target.context)
      } label: {
        HStack(spacing: ReadingStyle.columnSpacing) {
          ComposerAccountAvatar(
            account: composerAccount, owner: account, size: PostReplyBarMetrics.avatar)
          // At accessibility sizes the handle would not fit beside the picture: "Reply" alone.
          Group {
            if dynamicType.isAccessibilitySize {
              Text("Reply")
            } else {
              Text("Reply to @\(target.handle)…")
            }
          }
          .foregroundStyle(Color(uiColor: .secondaryLabel))
          .lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, PostReplyBarMetrics.avatarInset)
        .padding(.trailing, ReadingStyle.cardInset)
        .frame(minHeight: ReadingStyle.minimumTap)
        .contentShape(Capsule())
      }
      .buttonStyle(.plain)
      .floatingGlass(in: Capsule(), interactive: true)
      .accessibilityLabel(Text("Reply to @\(target.handle)"))
      .accessibilityIdentifier("post-reply-bar")
      .padding(.vertical, ReadingStyle.columnSpacing)
      .readingColumn()
    }
  }

#else
  struct PostReplyBar: View {
    let target: PostReplyTarget
    let account: AccountRef
    var body: some View { EmptyView() }
  }
#endif

nonisolated enum PostReplyBarMetrics {
  /// The account's picture inside the 44 pt capsule, with the same margin on every side.
  static let avatar: CGFloat = 32
  static let avatarInset: CGFloat = (ReadingStyle.minimumTap - avatar) / 2
}
