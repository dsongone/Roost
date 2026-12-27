import Foundation
import RoostIdentity
import RoostMedia
import Synchronization
import Testing

private actor TestBackgroundHost: BackgroundExecutionHost {
  private var expirations: [@Sendable () -> Void] = []
  private(set) var endedCount = 0

  func begin(named name: String, expired: @escaping @Sendable () -> Void)
    -> (any BackgroundAssertion)?
  {
    expirations.append(expired)
    return TestBackgroundAssertion(host: self)
  }

  func expireLatest() {
    expirations.last?()
  }

  func recordEnd() {
    endedCount += 1
  }
}

private struct TestBackgroundAssertion: BackgroundAssertion {
  let host: TestBackgroundHost
  func end() async { await host.recordEnd() }
}

private actor TaskGate {
  private var entered = false
  private var released = false
  private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func pause() async {
    entered = true
    for waiter in arrivalWaiters { waiter.resume() }
    arrivalWaiters.removeAll()
    guard !released else { return }
    await withCheckedContinuation { releaseWaiters.append($0) }
  }

  func waitUntilEntered() async {
    guard !entered else { return }
    await withCheckedContinuation { arrivalWaiters.append($0) }
  }

  func release() {
    released = true
    for waiter in releaseWaiters { waiter.resume() }
    releaseWaiters.removeAll()
  }
}

struct MediaTaskCenterTests {
  private let owner = AccountRef(
    id: AccountID(userID: "synthetic-media-task"), sessionGeneration: 1)

  private func makeResult(id: UUID) -> UploadResult {
    UploadResult(
      task: id, owner: owner, purpose: .post, mediaID: "media-42", byteCount: 1_000,
      sha256: String(repeating: "a", count: 64))
  }

  @Test func performTracksMonotonicProgressAndCompletesWithoutProgressListeners() async throws {
    let host = TestBackgroundHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let expected = makeResult(id: id)

    let observedWhileRunning = Mutex<MediaTaskState?>(nil)
    let result = try await center.perform(id, owner: owner) { update in
      let first = UploadProgress(
        stage: .appending, transferredBytes: 250, confirmedBytes: 0, totalBytes: 1_000)
      let second = UploadProgress(
        stage: .appending, transferredBytes: 1_000, confirmedBytes: 1_000, totalBytes: 1_000)
      let regressive = UploadProgress(
        stage: .appending, transferredBytes: 500, confirmedBytes: 0, totalBytes: 1_000)
      update(first)
      update(second)
      update(regressive)
      // Synchronously queryable via state(of:) without requiring progress-listener Tasks.
      let state = await center.state(of: id)
      observedWhileRunning.withLock { $0 = state }
      return expected
    }
    #expect(result == expected)
    #expect(
      observedWhileRunning.withLock { $0 }
        == .running(
          UploadProgress(
            stage: .appending, transferredBytes: 1_000, confirmedBytes: 1_000, totalBytes: 1_000)))
    #expect(await center.state(of: id) == .completed(expected))
    #expect(await host.endedCount == 1)
  }

  @Test func performCancellationWaitsForUploadUnwindAndAssertionRelease() async throws {
    let host = TestBackgroundHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let gate = TaskGate()
    let unwound = Mutex(false)
    let returned = Mutex(false)

    let caller = Task {
      defer { returned.withLock { $0 = true } }
      return try await center.perform(id, owner: owner) { update in
        update(
          UploadProgress(
            stage: .appending, transferredBytes: 100, confirmedBytes: 0, totalBytes: 1_000))
        // Deliberately wait on a non-cancellable gate to simulate cleanup/unwind before exit.
        await gate.pause()
        unwound.withLock { $0 = true }
        throw CancellationError()
      }
    }

    await gate.waitUntilEntered()
    caller.cancel()
    await Task.yield()
    // `perform` must NOT return before the work task has unwound.
    #expect(returned.withLock { $0 } == false)
    #expect(unwound.withLock { $0 } == false)
    #expect(await host.endedCount == 0)

    await gate.release()
    await #expect(throws: CancellationError.self) {
      _ = try await caller.value
    }
    #expect(unwound.withLock { $0 } == true)
    #expect(await host.endedCount == 1)
    #expect(await center.state(of: id) == .cancelled)
  }

  @Test func backgroundExpiryInterruptsPerformAndEndsAssertion() async throws {
    let host = TestBackgroundHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let gate = TaskGate()

    let caller = Task {
      try await center.perform(id, owner: owner) { _ in
        await gate.pause()
        return makeResult(id: id)
      }
    }

    await gate.waitUntilEntered()
    await host.expireLatest()
    await gate.release()

    do {
      _ = try await caller.value
      Issue.record("Expected background expiration interruption")
    } catch MediaTaskExecutionError.interrupted(.backgroundExpired) {
      // Expected
    }
    #expect(await host.endedCount == 1)
    #expect(await center.state(of: id) == .interrupted(.backgroundExpired))
  }

  @Test func updatesStreamDeliversMonotonicProgressAndFinalStateWhenSubscribed() async throws {
    let host = TestBackgroundHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let expected = makeResult(id: id)
    let startedGate = TaskGate()

    let runner = Task {
      try await center.perform(id, owner: owner) { update in
        await startedGate.pause()
        update(
          UploadProgress(
            stage: .appending, transferredBytes: 400, confirmedBytes: 0, totalBytes: 1_000))
        update(
          UploadProgress(
            stage: .appending, transferredBytes: 200, confirmedBytes: 0, totalBytes: 1_000))
        update(
          UploadProgress(
            stage: .appending, transferredBytes: 1_000, confirmedBytes: 1_000, totalBytes: 1_000))
        return expected
      }
    }

    await startedGate.waitUntilEntered()
    let stream = await center.updates(for: id)
    await startedGate.release()

    var states: [MediaTaskState] = []
    for await state in stream {
      states.append(state)
    }
    let result = try await runner.value
    #expect(result == expected)
    #expect(states.first == .running(nil))
    #expect(states.last == .completed(expected))
    // Regressive 200-byte tick must never be emitted.
    #expect(
      !states.contains(
        .running(
          UploadProgress(
            stage: .appending, transferredBytes: 200, confirmedBytes: 0, totalBytes: 1_000))))
  }
}
