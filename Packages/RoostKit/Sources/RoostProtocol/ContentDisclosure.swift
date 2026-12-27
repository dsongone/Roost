public import RoostDomain
public import RoostIdentity

extension ContentDisclosure {
  /// A complete post object omits the field when it has no declaration; that is a clear.
  /// A sparse or preview object without a complete post body keeps omission as `.missing`
  /// while still honoring an explicit `content_disclosure` value or `null`.
  public static func decodeTweet(_ tweet: JSONValue) -> FieldInput<ContentDisclosure> {
    decodeTweet(tweet, isComplete: hasCompleteTweetShape(tweet))
  }

  static func decodeTweet(_ tweet: JSONValue, isComplete: Bool) -> FieldInput<ContentDisclosure> {
    if let value = tweet.at(["content_disclosure"]) { return decode(value) }
    return isComplete ? .null : .missing
  }

  private static func hasCompleteTweetShape(_ tweet: JSONValue) -> Bool {
    let kind =
      tweet.at(["__typename"])?.stringValue ?? tweet.at(["entryType"])?.stringValue
      ?? tweet.at(["itemType"])?.stringValue ?? tweet.at(["type"])?.stringValue
    guard kind == nil || kind == "Tweet" else { return false }
    let hasAuthor =
      WirePaths.postAuthor.contains(where: { path in
        guard let raw = tweet.at(path), raw != .null else { return false }
        let user = raw.at(["result"]) ?? raw
        return WirePaths.remoteID.contains(where: { !(user.at($0)?.stringValue ?? "").isEmpty })
          || !(raw.at(["rest_id"])?.stringValue ?? "").isEmpty
      }) || !(tweet.at(["legacy", "user_id_str"])?.stringValue ?? "").isEmpty
    let hasText =
      WirePaths.postText.contains(where: { tweet.at($0)?.stringValue != nil })
      || tweet.at(["note_tweet", "note_tweet_results", "result", "text"])?.stringValue != nil
    return hasAuthor && hasText
  }

  /// Missing is not stated; null is an explicitly cleared declaration; malformed is not stated.
  public static func decode(_ value: JSONValue?) -> FieldInput<ContentDisclosure> {
    guard let value else { return .missing }
    if value == .null { return .null }
    guard let object = value.objectValue,
      object.keys.allSatisfy({ $0.utf8.count <= 128 })
    else { return .missing }
    var paid = false
    if let advertising = object["advertising_disclosure"] {
      guard advertising.objectValue != nil else { return .missing }
      if let raw = advertising.at(["is_paid_promotion"]), raw != .null {
        guard let value = raw.boolValue else { return .missing }
        paid = value
      }
    }
    var ai = false
    var source: String?
    if let generated = object["ai_generated_disclosure"] {
      guard generated.objectValue != nil else { return .missing }
      if let raw = generated.at(["has_ai_generated_media"]), raw != .null {
        guard let value = raw.boolValue else { return .missing }
        ai = value
      }
      if let raw = generated.at(["ai_generated_detection_source"]), raw != .null {
        guard let value = raw.stringValue, !value.isEmpty, value.utf8.count <= 128 else {
          return .missing
        }
        source = value
      }
    }
    return .value(
      ContentDisclosure(paidPromotion: paid, aiGeneratedMedia: ai, aiDetectionSource: source))
  }
}
