import Foundation
import RoostDomain
import RoostIdentity
import RoostText

/// Per-body snapshot of a quoted post's derived translation state, computed once per
/// `TimelineQuoteCard` body evaluation.
struct QuoteTranslationSnapshot: Equatable {
  let isUsingCloudTranslation: Bool
  let canTranslate: Bool
  let input: PostTranslationInput
  let displayState: PostTranslationState
  let failureReason: PostTranslationError?
  let shownTranslation: RoostDomain.Translation?
  let hasTranslationControls: Bool
  let displayedBody: ReadingBody?
  let bilingualTranslatedBody: ReadingBody?

  static func resolve(
    quote: QuoteRowModel,
    owner: AccountRef,
    previewOnly: Bool,
    history: Bool,
    allowsAutomatic: Bool = true,
    reply: Bool = false,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel
  ) -> QuoteTranslationSnapshot {
    let config = translationSettings?.configuration ?? .default
    let service = translation.manualChoice ? config.manual : config.automatic
    let isUsingCloud = service.isCloud
    let canTranslate = Self.canTranslate(
      quote: quote, previewOnly: previewOnly, history: history,
      isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let automaticResolution = Self.evaluateAutomatic(
      quote: quote, owner: owner, canTranslate: canTranslate,
      displayMode: allowsAutomatic ? displayMode : .original,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      allowPendingDetection: true)
    let effectiveAutomatic = automaticResolution.isEnabled
    let showsTranslation =
      !previewOnly && !history
      && (preferences?.previewTranslation != false || effectiveAutomatic
        || translation.showsManualResult)
    let wanted =
      translation.hasRequest || (canTranslate && effectiveAutomatic)
    let request: PostTranslationRequest? =
      if wanted, let id = quote.id, let revision = quote.textRevision {
        PostTranslationSnapshot.makeRequest(
          owner: owner, id: id, revision: revision,
          service: service, reply: reply, preferences: preferences,
          translationSettings: translationSettings
        ) {
          quote.text.map { String($0.characters) }
        }
      } else {
        nil
      }
    let input = PostTranslationInput(
      request: request,
      embedded: isUsingCloud ? nil : quote.translation,
      automatic: effectiveAutomatic,
      eligible: canTranslate,
      active: !previewOnly && !history,
      pendingLanguageCheck: automaticResolution.pendingCheck)
    let displayState: PostTranslationState =
      showsTranslation ? translation.displayState(for: request) : .idle
    let failureReason: PostTranslationError? =
      displayState == .failed ? translation.failureReason(for: request) : nil
    let shownTranslation: RoostDomain.Translation? =
      showsTranslation ? displayState.visibleTranslation(for: request?.textRevision) : nil
    let hasTranslationControls: Bool =
      if !showsTranslation {
        false
      } else {
        switch displayState {
        case .translating, .unavailable, .failed: true
        case .idle, .translated: shownTranslation != nil || canTranslate
        }
      }
    let translatedBody: ReadingBody? = shownTranslation.map {
      translation.renderedBody(for: $0, original: quote.textDocument)
    }
    let displayedBody: ReadingBody? =
      if let original = quote.text {
        if displayMode != .bilingual, let translatedBody {
          translatedBody
        } else {
          ReadingBody(text: original, script: quote.script ?? TextScript(original))
        }
      } else {
        nil
      }
    let bilingualTranslatedBody: ReadingBody? =
      displayMode == .bilingual ? translatedBody : nil
    return QuoteTranslationSnapshot(
      isUsingCloudTranslation: isUsingCloud,
      canTranslate: canTranslate,
      input: input,
      displayState: displayState,
      failureReason: failureReason,
      shownTranslation: shownTranslation,
      hasTranslationControls: hasTranslationControls,
      displayedBody: displayedBody,
      bilingualTranslatedBody: bilingualTranslatedBody)
  }

  static func askedInput(
    quote: QuoteRowModel,
    owner: AccountRef,
    previewOnly: Bool,
    history: Bool,
    allowsAutomatic: Bool = true,
    reply: Bool = false,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel? = nil,
    manual: Bool = true
  ) -> PostTranslationInput {
    let config = translationSettings?.configuration ?? .default
    let service = manual ? config.manual : config.automatic
    let isUsingCloud = service.isCloud
    let canTranslate = Self.canTranslate(
      quote: quote, previewOnly: previewOnly, history: history,
      isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let effectiveAutomatic = Self.evaluateAutomatic(
      quote: quote, owner: owner, canTranslate: canTranslate,
      displayMode: allowsAutomatic ? displayMode : .original,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      allowPendingDetection: false
    ).isEnabled
    let request: PostTranslationRequest? =
      if let id = quote.id, let revision = quote.textRevision {
        PostTranslationSnapshot.makeRequest(
          owner: owner, id: id, revision: revision,
          service: service, reply: reply, preferences: preferences,
          translationSettings: translationSettings
        ) {
          quote.text.map { String($0.characters) }
        }
      } else {
        nil
      }
    return PostTranslationInput(
      request: request,
      embedded: isUsingCloud ? nil : quote.translation,
      automatic: effectiveAutomatic,
      eligible: canTranslate,
      active: !previewOnly && !history)
  }

  private static func canTranslate(
    quote: QuoteRowModel, previewOnly: Bool, history: Bool, isUsingCloudTranslation: Bool
  ) -> Bool {
    guard quote.available, !history, !previewOnly, quote.id != nil,
      quote.text?.characters.isEmpty == false
    else { return false }
    if isUsingCloudTranslation { return true }
    return quote.translation != nil || quote.translatable == true
  }

  private static func evaluateAutomatic(
    quote: QuoteRowModel,
    owner: AccountRef,
    canTranslate: Bool,
    displayMode: TranslationDisplayMode,
    isUsingCloudTranslation: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel?,
    allowPendingDetection: Bool
  ) -> AutomaticResolution {
    guard displayMode != .original,
      preferences?.automaticTranslation == true,
      preferences?.autoTranslateQuotes != false
    else { return .disabled }
    if isUsingCloudTranslation, translationSettings?.isActiveCloudServiceReadyForAuto != true {
      return .disabled
    }
    return .resolve(
      quote, owner: owner, skipped: preferences?.translationSkipLanguages,
      translation: translation,
      mayDetect: allowPendingDetection && canTranslate)
  }
}
