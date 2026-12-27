import Foundation
import RoostDomain
import RoostIdentity

nonisolated struct PreparedFilterLoad: Sendable {
  let stored: StoredFilterRules
  let compiled: Result<FilterRuleSet, FilterActivationFailure>
  let feedKeywords: KeywordMatcher
  let replyKeywords: KeywordMatcher
  let hardLabor: HardLaborHandleMatcher
}

nonisolated enum KeywordSaveResult: Sendable {
  case saved(KeywordFilterList, KeywordMatcher)
  case invalid(KeywordFilterValidationError)
  case failed
}

nonisolated enum FilterRulesBackground {
  static func startLoad(
    after previous: Task<Void, Never>?,
    store: any FilterRuleStoring,
    owner: AccountRef,
    deliver: @escaping @MainActor @Sendable (PreparedFilterLoad?) -> Void
  ) -> Task<Void, Never> {
    Task {
      await previous?.value
      let prepared = await loadAndPrepare(store: store, owner: owner)
      await deliver(prepared)
    }
  }

  @concurrent
  static func loadAndPrepare(
    store: any FilterRuleStoring, owner: AccountRef
  ) async -> PreparedFilterLoad? {
    do {
      let stored = try await store.read(owner: owner)
      let compiled = FilterRuleSet.compile(stored.local + stored.bundles.flatMap(\.rules))
      let feedKeywords = (stored.keywords[.feed] ?? .empty).makeMatcher()
      let replyKeywords = (stored.keywords[.replies] ?? .empty).makeMatcher()
      let hardLabor = stored.hardLabor.makeMatcher()
      return PreparedFilterLoad(
        stored: stored, compiled: compiled, feedKeywords: feedKeywords,
        replyKeywords: replyKeywords, hardLabor: hardLabor)
    } catch {
      return nil
    }
  }

  @concurrent
  static func prepareAndSaveKeywords(
    _ text: String, scope: KeywordFilterScope, owner: AccountRef, store: any FilterRuleStoring
  ) async -> KeywordSaveResult {
    let list: KeywordFilterList
    do { list = try KeywordFilterList(text: text) } catch { return .invalid(error) }
    do {
      try await store.saveKeywords(list, scope: scope, owner: owner)
    } catch {
      return .failed
    }
    return .saved(list, list.makeMatcher())
  }

  @concurrent
  static func saveHardLaborAndMakeMatcher(
    _ list: HardLaborFilterList, owner: AccountRef, store: any FilterRuleStoring
  ) async -> HardLaborHandleMatcher? {
    do {
      try await store.saveHardLabor(list, owner: owner)
    } catch {
      return nil
    }
    return list.makeMatcher()
  }
}
