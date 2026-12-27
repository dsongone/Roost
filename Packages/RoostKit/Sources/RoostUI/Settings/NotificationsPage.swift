import RoostDomain
import RoostIdentity
import SwiftUI

struct NotificationsPage: View {
  let account: AccountRef
  let reading: ReadingServices
  @State private var tab = NotificationTab.all
  /// Each visited tab keeps its page and reading place; switching back shows it as it was.
  @State private var visited: Set<NotificationTab> = [.all]
  @State private var keyboardSelection = ReadingKeyboardSelection()
  @Environment(\.timelinePageVisible) private var active
  @Environment(\.readingServices.notificationAttention) private var attention
  @Environment(\.readingServices.preferences) private var preferences
  var body: some View {
    let allTitle = tabTitle(.all)
    let mentionsTitle = tabTitle(.mentions)
    let picker = Picker("Notifications", selection: $tab) {
      Text(verbatim: allTitle).tag(NotificationTab.all)
        .accessibilityIdentifier("notification-tab-all")
      Text(verbatim: mentionsTitle).tag(NotificationTab.mentions)
        .accessibilityIdentifier("notification-tab-mentions")
    }
    ZStack {
      ForEach(NotificationTab.allCases.filter(visited.contains), id: \.self) { shown in
        TimelinePageView(
          query: query(shown), account: account, reader: reading.reader,
          images: reading.images, environment: reading.network.environment, seen: reading.seen
        )
        .ownsNavigationChrome(false)
        .environment(\.timelinePageVisible, active && tab == shown)
        .opacity(tab == shown ? 1 : 0)
        .allowsHitTesting(tab == shown)
        .accessibilityHidden(tab != shown)
      }
    }
    .pageSegments {
      picker.categoryPickerStyle().readingColumn()
        .accessibilityIdentifier("notification-tabs")
    }
    .stackedTimelineNavigation(query: query(tab), account: account)
    .environment(\.readingKeyboardSelection, keyboardSelection)
    // Coming back from a post counts as a new visit, as switching tabs does.
    .onAppear { attention?.beginVisit(tab, preferences: preferences) }
    .onChange(of: active) {
      if active { attention?.beginVisit(tab, preferences: preferences) }
    }
    .onChange(of: tab, initial: true) {
      attention?.beginVisit(tab, preferences: preferences)
      visited.insert(tab)
      keyboardSelection.select(query(tab), owner: account)
    }
    .onChange(of: account) { keyboardSelection.select(query(tab), owner: account) }
  }

  private func query(_ tab: NotificationTab) -> QueryIdentity {
    QueryIdentity(account: account.id, timeline: .notifications, child: tab.queryChild)
  }

  private func tabTitle(_ tab: NotificationTab) -> String {
    let title = tab == .all ? String(localized: "All") : String(localized: "Mentions")
    return attention?.hasNew(for: tab) == true ? title + " •" : title
  }
}
