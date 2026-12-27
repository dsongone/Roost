#if DEBUG
  public import Foundation
  import SwiftUI

  /// Debug-only immutable playback URL hook for tests, completely compiled out of Release.
  @MainActor public struct DebugProbeSink {
    public let playbackURL: ((URL) -> URL?)?

    public init(playbackURL: ((URL) -> URL?)? = nil) {
      self.playbackURL = playbackURL
    }
  }

  #if canImport(UIKit)
    struct ComposerRenderedFramesKey: SwiftUI.PreferenceKey {
      static let defaultValue: [String: [CGRect]] = [:]
      static func reduce(value: inout [String: [CGRect]], nextValue: () -> [String: [CGRect]]) {
        for (key, rects) in nextValue() {
          value[key, default: []].append(contentsOf: rects)
        }
      }
    }

    extension View {
      func reportComposerFrame(_ identifier: String) -> some View {
        background {
          GeometryReader { proxy in
            Color.clear.preference(
              key: ComposerRenderedFramesKey.self,
              value: [identifier: [proxy.frame(in: .global)]])
          }
        }
      }
    }
  #endif
#endif
