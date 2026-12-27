import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class SearchSafetyModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var value: SearchSafety?
  public private(set) var loading = false
  public private(set) var pendingSettings: Set<SearchSafetySetting> = []
  public var busy: Bool { !pendingSettings.isEmpty }
  public private(set) var failed = false
  public private(set) var result: PostActionResult<SearchSafetyRead>?
  @ObservationIgnored private let source: (any SearchSafetyChanging)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private let automaticRead = AutomaticReadCoalescer()
  @ObservationIgnored private var observation: RequestObservation?
  @ObservationIgnored private var confirmedValue: SearchSafety?
  @ObservationIgnored private var optimistic: [SearchSafetySetting: Bool] = [:]
  @ObservationIgnored private let writes =
    ToggleWriteQueue<SearchSafetySetting, SearchSafetyRead>()
  public var available: Bool { source != nil }
  public var writable: Bool {
    !isInvalidated && confirmedValue != nil && !loading && !failed && result?.outcome != .unknown
  }
  public func isPending(_ setting: SearchSafetySetting) -> Bool {
    pendingSettings.contains(setting)
  }
  public init(source: (any SearchSafetyChanging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    automaticRead.cancel()
    writes.stop()
    generation = UUID()
    confirmedValue = nil
    optimistic = [:]
    pendingSettings = []
    value = nil
    observation = nil
    result = nil
    loading = false
    failed = false
  }
  /// Display reads survive view reconstruction; explicit reloads remain fresh.
  public func loadIfNeeded() async {
    guard !isInvalidated, owner != nil else { return }
    await automaticRead.run(
      shouldStart: { !loading && !busy && !(confirmedValue != nil && !failed) },
      canExecute: { !self.isInvalidated && !self.loading && !self.busy },
      load: { await self.load() })
  }
  public func load() async {
    guard !isInvalidated, let owner, let source, !busy else { return }
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    // The shown settings stay through a refresh and a failed one.
    defer { if generation == ticket { loading = false } }
    do {
      let read = try await source.read(owner: owner, fresh: true)
      guard !isInvalidated, generation == ticket, self.owner == owner else { return }
      try Task.checkCancellation()
      guard install(read, owner: owner) else { return }
      if result?.outcome == .unknown { result = nil }
      republish()
    } catch {
      guard !isInvalidated, generation == ticket, self.owner == owner else { return }
      if !Task.isCancelled { failed = true }
    }
  }
  public func change(_ setting: SearchSafetySetting, enabled: Bool) async {
    guard !isInvalidated, let owner, let source, writable else { return }
    let ticket = generation
    await writes.submit(
      enabled, for: setting,
      publish: { pending in
        optimistic = pending
        pendingSettings = Set(pending.keys)
        republish()
      },
      canSend: { self.generation == ticket && self.owner == owner && self.writable },
      send: { await source.change(setting, enabled: enabled, owner: owner) },
      receive: { changed in
        guard !isInvalidated, generation == ticket, self.owner == owner else { return }
        guard let effective = changed.acceptingSettingsChange() else { return }
        result = effective
        if case .confirmed = effective.outcome, let read = effective.value {
          _ = install(read, owner: owner)
        } else if effective.requiresSettingsRefresh {
          confirmedValue = nil
          writes.discardWaiting()
        }
      })
  }
  private func republish() {
    if var base = confirmedValue {
      for (setting, enabled) in optimistic {
        base = base.changing(setting, enabled: enabled)
      }
      value = base
    } else {
      value = nil
    }
  }
  private func install(_ read: SearchSafetyRead, owner: AccountRef) -> Bool {
    guard let next = read.observation, next.owner == owner else { return false }
    if let observation {
      guard next.clock == observation.clock, next.sequence > observation.sequence else {
        return false
      }
    }
    observation = next
    confirmedValue = read.value
    return true
  }
}
