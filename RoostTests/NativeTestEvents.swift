import UIKit

/// Rendering is checked on actual display callbacks; waiting never invents a render delay.
@MainActor private final class NativeFrames: NSObject {
  let events = TestEvents<Void>(bufferingPolicy: .bufferingNewest(1))
  private var link: CADisplayLink?
  func start() {
    let link = CADisplayLink(target: self, selector: #selector(frame))
    self.link = link
    link.add(to: .main, forMode: .common)
  }
  @objc private func frame() { events.send(()) }
  func stop() {
    link?.invalidate()
    link = nil
    events.finish()
  }
}

@MainActor func waitForNativeFrame(
  timeout: Duration = .seconds(5),
  _ condition: @escaping @MainActor @Sendable () async throws -> Bool
) async throws {
  try await withTestDeadline(timeout) { try await observeNativeFrames(condition) }
}

@MainActor private func observeNativeFrames(
  _ condition: @escaping @MainActor @Sendable () async throws -> Bool
) async throws {
  let frames = NativeFrames()
  frames.start()
  defer { frames.stop() }
  var iterator = frames.events.stream.makeAsyncIterator()
  while !(try await condition()) {
    guard await iterator.next() != nil else { throw CancellationError() }
  }
}

@MainActor func nextNativeFrame() async throws {
  try await withTestDeadline(.seconds(5)) { try await observeOneNativeFrame() }
}

@MainActor private func observeOneNativeFrame() async throws {
  let frames = NativeFrames()
  frames.start()
  defer { frames.stop() }
  _ = try await frames.events.next()
}
