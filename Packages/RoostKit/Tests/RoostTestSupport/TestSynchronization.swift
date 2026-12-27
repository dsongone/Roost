import Observation

public enum TestWaitFailure: Error { case timedOut }

/// A genuine deadline for external callbacks, rather than a delay used to order work.
@MainActor public func waitForObservation(
  _ condition: @escaping @MainActor @Sendable () -> Bool, timeout: Duration
) async throws {
  try await withTestDeadline(timeout) { try await waitForSendableObservation(condition) }
}

@MainActor private func waitForSendableObservation(
  _ condition: @escaping @MainActor @Sendable () -> Bool
) async throws {
  try await waitForObservation { condition() }
}

/// Cancels and drains the losing child, including when an external event never arrives.
public func withTestDeadline(
  _ timeout: Duration, operation: @escaping @Sendable () async throws -> Void
) async throws {
  try await withThrowingTaskGroup(of: Void.self) { group in
    defer { group.cancelAll() }
    group.addTask { try await operation() }
    group.addTask {
      try await ContinuousClock().sleep(for: timeout)
      throw TestWaitFailure.timedOut
    }
    _ = try await group.next()
  }
}

/// Registers before suspending, then rechecks after the observed mutation has completed.
/// The caller's test time limit bounds missing events; cancellation never reports success.
@MainActor public func waitForObservation(_ condition: () -> Bool) async throws {
  while true {
    try Task.checkCancellation()
    let (changes, changed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let satisfied = withObservationTracking({ condition() }, onChange: { changed.yield(()) })
    if satisfied { return }
    var iterator = changes.makeAsyncIterator()
    guard await iterator.next() != nil else { throw CancellationError() }
    changed.finish()
  }
}

/// A fixture's ordered events are buffered even when they happen before its waiter starts.
/// Each fixture has one consumer; it publishes only after its corresponding state is ready.
public struct TestEvents<Value: Sendable>: Sendable {
  public let stream: AsyncStream<Value>
  private let continuation: AsyncStream<Value>.Continuation
  public init(bufferingPolicy: AsyncStream<Value>.Continuation.BufferingPolicy = .unbounded) {
    let pair = AsyncStream<Value>.makeStream(bufferingPolicy: bufferingPolicy)
    stream = pair.stream
    continuation = pair.continuation
  }
  public func send(_ value: Value) { continuation.yield(value) }
  public func finish() { continuation.finish() }
  public func next(where matches: @Sendable (Value) -> Bool = { _ in true }) async throws -> Value {
    for await value in stream {
      try Task.checkCancellation()
      if matches(value) { return value }
    }
    throw CancellationError()
  }
}
