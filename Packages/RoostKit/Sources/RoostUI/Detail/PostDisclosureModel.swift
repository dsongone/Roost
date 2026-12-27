import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity

/// The own-post content declaration state, shared by every menu on one account session. A
/// write is confirmed by X's acknowledgement; switching accounts makes late results ineligible.
@MainActor @Observable
public final class PostDisclosureModel {
  private let manager: (any ContentDisclosureManaging)?
  private let reader: TimelineReader?
  private let updates: PostManagementUpdates?
  let owner: AccountRef?
  private var isInvalidated = false
  private var generation = UUID()
  private(set) var values: [PostIdentity: DisclosureSnapshot] = [:]
  private(set) var pending: Set<PostIdentity> = []
  /// Writes under way; a read alone never holds the sheet open.
  private(set) var saving: Set<PostIdentity> = []
  private(set) var failures: [PostIdentity: PostManagementFailure] = [:]
  /// Posts whose last write had an unknown outcome; only a post-write successful refresh clears it.
  private(set) var unconfirmedWrites: Set<PostIdentity> = []
  public var failed: Set<PostIdentity> { Set(failures.keys) }
  private(set) var cacheFailed: Set<PostIdentity> = []

  public init(
    manager: (any ContentDisclosureManaging)?, reader: TimelineReader? = nil,
    updates: PostManagementUpdates? = nil, owner: AccountRef? = nil
  ) {
    self.manager = manager
    self.reader = reader
    self.updates = updates
    self.owner = owner
  }
  public var available: Bool { manager != nil }

  func isWriteBlocked(for post: PostIdentity) -> Bool {
    unconfirmedWrites.contains(post) || failures[post] == .unknown
  }

  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    values = [:]
    pending = []
    saving = []
    failures = [:]
    unconfirmedWrites = []
    cacheFailed = []
  }

  func refresh(_ target: PostManagementTarget) async {
    guard let manager, !isInvalidated, owner == target.owner, !pending.contains(target.post) else {
      return
    }
    let token = generation
    pending.insert(target.post)
    do {
      let result = try await manager.refreshDisclosure(target)
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      guard result.target == target else { throw PostManagementError.unconfirmed }
      values[target.post] = result
      failures.removeValue(forKey: target.post)
      unconfirmedWrites.remove(target.post)
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      failures[target.post] = ReplyPermissionsModel.failure(error)
    }
    pending.remove(target.post)
  }

  func change(_ desired: ContentDisclosure, target: PostManagementTarget) async -> Bool {
    guard let manager, !isInvalidated, owner == target.owner, !pending.contains(target.post),
      !isWriteBlocked(for: target.post), let before = values[target.post], before.target == target,
      before.disclosure.canEditDeclarations
    else { return false }
    let token = generation
    pending.insert(target.post)
    saving.insert(target.post)
    defer { saving.remove(target.post) }
    do {
      let result = try await manager.changeDisclosure(desired, target: target)
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      guard result.target == target,
        result.disclosure.paidPromotion == desired.paidPromotion,
        result.disclosure.aiGeneratedMedia == desired.aiGeneratedMedia
      else { throw PostManagementError.unconfirmed }
      values[target.post] = result
      failures.removeValue(forKey: target.post)
      unconfirmedWrites.remove(target.post)
      var saved = true
      do {
        try await reader?.invalidatePostManagement(
          target.post, owner: target.owner, profileChanged: false)
      } catch { saved = false }
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      if saved { cacheFailed.remove(target.post) } else { cacheFailed.insert(target.post) }
      updates?.confirm(target.post, owner: target.owner, profileChanged: false)
      pending.remove(target.post)
      return true
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      let failure = ReplyPermissionsModel.failure(error)
      failures[target.post] = failure
      if failure == .unknown {
        unconfirmedWrites.insert(target.post)
      }
      pending.remove(target.post)
      return false
    }
  }

  public func failure(for post: PostIdentity) -> PostManagementFailure? {
    failures[post]
  }
}
