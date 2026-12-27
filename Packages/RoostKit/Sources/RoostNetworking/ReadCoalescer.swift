public import Foundation

public struct CoalescerStatistics: Sendable, Equatable {
  public let flights: Int
  public let waiters: Int
}

/// One still-active waiter participating in a coalesced read flight, identified by its unique
/// waiter token so the flight can revalidate remaining participants if an earlier waiter cancels.
public struct CoalescedParticipant<Value: Sendable>: Sendable {
  public let id: UUID
  public let value: Value

  public init(id: UUID, value: Value) {
    self.id = id
    self.value = value
  }
}

/// Deduplicates concurrent idempotent reads that share an identical request fingerprint (including
/// account, credential revision, query generation and encoded parameters). Cancelling one waiter
/// only cancels that caller; the underlying flight is cancelled only when the last waiter leaves.
public actor ReadFlightCoalescer<Key: Hashable & Sendable, Value: Sendable> {
  private struct Waiter {
    let continuation: CheckedContinuation<Value, any Error>
    let participant: (any Sendable)?
  }
  private struct Flight {
    let id: UUID
    let startedAt: ContinuousClock.Instant
    let task: Task<Void, Never>
    var order: [UUID]
    var waiters: [UUID: Waiter]
  }
  private var flights: [Key: Flight] = [:]
  private var observers: [UUID: AsyncStream<CoalescerStatistics>.Continuation] = [:]
  public init() {}

  public func observations() -> AsyncStream<CoalescerStatistics> {
    let id = UUID()
    let pair = AsyncStream<CoalescerStatistics>.makeStream(bufferingPolicy: .bufferingNewest(1))
    observers[id] = pair.continuation
    pair.continuation.yield(statistics)
    pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
    return pair.stream
  }
  private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
  public var statistics: CoalescerStatistics {
    CoalescerStatistics(
      flights: flights.count, waiters: flights.values.reduce(0) { $0 + $1.waiters.count })
  }
  private func publish() { for observer in observers.values { observer.yield(statistics) } }

  /// Ordinary reads share the existing flight. A freshness boundary may only share a flight
  /// created after that boundary; an older flight keeps its existing waiters and cancellation.
  public func perform(
    key: Key, notBefore: ContinuousClock.Instant? = nil,
    operation: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    try await perform(key: key, notBefore: notBefore, participant: ()) { _ in
      try await operation()
    }
  }

  /// Shares an in-flight read while exposing the currently active waiter payloads to the flight
  /// task so pre-dispatch checks can move to a still-active waiter after an earlier waiter leaves.
  public func perform<Participant: Sendable>(
    key: Key, notBefore: ContinuousClock.Instant? = nil,
    participant: Participant,
    operation:
      @escaping @Sendable (@escaping @Sendable () async -> [CoalescedParticipant<Participant>])
      async throws -> Value
  ) async throws -> Value {
    let waiter = UUID()
    if let notBefore, let flight = flights[key], flight.startedAt < notBefore {
      try Task.checkCancellation()
      let single = CoalescedParticipant(id: waiter, value: participant)
      let value = try await operation { Task.isCancelled ? [] : [single] }
      try Task.checkCancellation()
      return value
    }
    let value: Value = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        if flights[key] != nil {
          flights[key]?.order.append(waiter)
          flights[key]?.waiters[waiter] = Waiter(
            continuation: continuation, participant: participant)
        } else {
          let id = UUID()
          // Capture before the task can dispatch HTTP: this is a conservative lower bound.
          let startedAt = ContinuousClock.now
          let activeParticipants: @Sendable () async -> [CoalescedParticipant<Participant>] = {
            [weak self] in
            await self?.participants(key: key, id: id, as: Participant.self) ?? []
          }
          let task = Task.detached { [weak self] in
            let result: Result<Value, any Error>
            do {
              result = .success(try await operation(activeParticipants))
            } catch {
              result = .failure(error)
            }
            await self?.finish(key: key, id: id, result: result)
          }
          flights[key] = Flight(
            id: id, startedAt: startedAt, task: task, order: [waiter],
            waiters: [waiter: Waiter(continuation: continuation, participant: participant)])
        }
        publish()
      }
    } onCancel: {
      Task { await self.cancel(key: key, waiter: waiter) }
    }
    try Task.checkCancellation()
    return value
  }

  private func participants<Participant: Sendable>(
    key: Key, id: UUID, as _: Participant.Type
  ) -> [CoalescedParticipant<Participant>] {
    guard let flight = flights[key], flight.id == id else { return [] }
    return flight.order.compactMap { waiterID in
      guard let value = flight.waiters[waiterID]?.participant as? Participant else { return nil }
      return CoalescedParticipant(id: waiterID, value: value)
    }
  }

  private func finish(key: Key, id: UUID, result: Result<Value, any Error>) {
    guard let flight = flights[key], flight.id == id else { return }
    flights.removeValue(forKey: key)
    for id in flight.order {
      flight.waiters[id]?.continuation.resume(with: result)
    }
    publish()
  }

  private func cancel(key: Key, waiter: UUID) {
    guard let removed = flights[key]?.waiters.removeValue(forKey: waiter) else { return }
    flights[key]?.order.removeAll { $0 == waiter }
    if flights[key]?.waiters.isEmpty == true {
      flights.removeValue(forKey: key)?.task.cancel()
    }
    removed.continuation.resume(throwing: CancellationError())
    publish()
  }
}

public typealias ReadCoalescer<Key: Hashable & Sendable> =
  ReadFlightCoalescer<Key, NetworkResponse>
