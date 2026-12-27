import AppIntents
import Foundation
import RoostComposition
import RoostDomain
import RoostUI
import SwiftUI

@main
struct RoostApp: App {
  @MainActor private static var currentHostModel: ApplicationModel?
  @State private var openingRequests: AppOpeningRequests
  @State private var model: ApplicationModel
  init() {
    let configuration = Self.launchConfiguration(registerDebugDefaults: true)
    let application = ApplicationModel(configuration: configuration)
    Self.currentHostModel = application
    _model = State(initialValue: application)
    let requests = AppOpeningRequests()
    _openingRequests = State(initialValue: requests)
    // App Intents exempts `shared` from isolation checking; registration happens once, here, on
    // the main actor before any intent can run.
    unsafe AppDependencyManager.shared.add(dependency: requests)
  }

  @MainActor static var hostModelForTesting: ApplicationModel? { currentHostModel }

  @MainActor static func launchConfiguration(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    registerDebugDefaults: Bool = false
  ) -> ApplicationConfiguration {
    var configuration = ApplicationConfiguration.production
    #if DEBUG
      if environment["ROOST_TEST_MODE"] == "1" {
        configuration.namespaceID = UUID()
      } else if registerDebugDefaults {
        // SwiftUI reports a ForEach slow path (subsystem com.apple.SwiftUI, category
        // "Invalid Configuration") and failed view reuse (category "GraphReuse").
        UserDefaults.standard.register(defaults: [
          "LogForEachSlowPath": true, "com.apple.SwiftUI.GraphReuseLogging": true,
        ])
      }
    #endif
    return configuration
  }

  var body: some Scene {
    let model = self.model
    // Post windows open a main window by this identifier when a shortcut arrives with no main
    // window open.
    WindowGroup(id: AppOpeningRequests.mainWindowID) {
      RoostRootView(model: model)
        .transformEnvironment(\.readingDiagnostics) { $0.appOpeningRequests = openingRequests }
        .task { model.startTelemetry() }
    }
    WindowGroup("Post", id: PostWindowRoute.windowID, for: PostWindowRoute.self) { destination in
      RoostRootView(model: model, postWindow: destination.wrappedValue)
        .transformEnvironment(\.readingDiagnostics) { $0.appOpeningRequests = openingRequests }
        .task { model.startTelemetry() }
    }
  }
}
