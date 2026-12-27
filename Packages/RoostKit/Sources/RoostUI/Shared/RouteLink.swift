import RoostDomain
import SwiftUI

/// Prefers the injected `openRoute` action so navigation works inside hosted `UICollectionView`
/// cells outside SwiftUI's `NavigationStack` graph, falling back to `NavigationLink`.
struct RouteLink<Label: View>: View {
  let route: AppRoute
  let label: Label
  @Environment(\.openRoute) private var openRoute

  init(_ route: AppRoute, @ViewBuilder label: () -> Label) {
    self.route = route
    self.label = label()
  }

  var body: some View {
    if let openRoute {
      Button {
        openRoute.open(route)
      } label: {
        label
      }
    } else {
      NavigationLink(value: route) {
        label
      }
    }
  }
}
