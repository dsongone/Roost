import Foundation
import Observation
import RoostDomain
import RoostIdentity
import SwiftUI

/// Badge attention follows existing reads and actual visible notification rows; no prefetch or
/// remote mark-read request is introduced. Late passive cache results cannot replace a live read.
@MainActor @Observable
final class NotificationAttention {
  let owner: AccountRef
  private(set) var hasNewAll = false
  private(set) var hasNewMentions = false
  private struct Attention {
    let fetchedAt: Date
    let unread: Set<String>
  }
  private var tabs: [NotificationTab: Attention] = [:]
  /// What had been read here when the shown visit to each tab began.
  private var seenBefore: [NotificationTab: NotificationViews] = [:]
  init(owner: AccountRef) { self.owner = owner }
  func update(_ state: TimelineState?, owner: AccountRef) {
    guard self.owner == owner, let state, state.query.account == owner.id,
      let tab = NotificationTab(query: state.query)
    else { return }
    guard let date = state.fetchedAt, tabs[tab].map({ date >= $0.fetchedAt }) ?? true else {
      return
    }
    let ids = Set(state.unreadEntries.filter { $0.value }.keys)
    tabs[tab] = Attention(fetchedAt: date, unread: ids)
  }
  func hasNew(owner: AccountRef, preferences: PreferencesModel, tab: NotificationTab = .all) -> Bool
  {
    guard self.owner == owner, preferences.account == owner else { return false }
    guard let unread = tabs[tab]?.unread, !unread.isEmpty else { return false }
    let viewed = preferences.notificationViews(for: tab)
    return unread.contains { !viewed.contains($0) }
  }
  /// The page opens or is returned to. Rows read before now lose their dot; those that first
  /// show during this visit keep it, so the dot says what is new since last time. X's own
  /// unread flag never clears here, as Roost does not tell X what was read.
  func beginVisit(_ tab: NotificationTab, preferences: PreferencesModel?) {
    guard let preferences, preferences.account == owner else { return }
    let seen = preferences.notificationViews(for: tab)
    if seenBefore[tab] != seen { seenBefore[tab] = seen }
  }
  /// Whether an unread row, which may stand for several notifications, is new in this visit.
  func marksNew(_ ids: [String], in tab: NotificationTab) -> Bool {
    guard let seen = seenBefore[tab] else { return true }
    return ids.contains { !seen.contains($0) }
  }
  /// Reads only the per-tab boolean so views that show a badge invalidate only when it flips.
  func hasNew(for tab: NotificationTab = .all) -> Bool {
    tab == .all ? hasNewAll : hasNewMentions
  }
  func setHasNew(_ value: Bool, for tab: NotificationTab) {
    switch tab {
    case .all:
      if hasNewAll != value { hasNewAll = value }
    case .mentions:
      if hasNewMentions != value { hasNewMentions = value }
    }
  }
}

/// Bridges `NotificationAttention` unread sets and `PreferencesModel` viewed lists into per-tab
/// booleans in an isolated zero-size view so scrolling notifications only invalidates the shell
/// and tab titles when a badge actually flips.
struct NotificationAttentionSync: View {
  let owner: AccountRef
  let attention: NotificationAttention
  let preferences: PreferencesModel

  var body: some View {
    let all = attention.hasNew(owner: owner, preferences: preferences, tab: .all)
    let mentions = attention.hasNew(owner: owner, preferences: preferences, tab: .mentions)
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .onChange(of: all, initial: true) { _, value in
        attention.setHasNew(value, for: .all)
      }
      .onChange(of: mentions, initial: true) { _, value in
        attention.setHasNew(value, for: .mentions)
      }
  }
}
