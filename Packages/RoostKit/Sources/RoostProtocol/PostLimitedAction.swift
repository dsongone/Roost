import Foundation
import RoostDomain
import RoostIdentity

extension PostLimitedAction {
  /// The wrapper carries only the observed media visibility object and list of limited actions,
  /// neither of which hides the post itself. Any other interstitial keeps it limited.
  static func keepsPostReadable(_ wrapper: JSONValue) -> Bool {
    wrapper.objectValue?.keys.allSatisfy {
      ["__typename", "tweet", "mediaVisibilityResults", "limitedActionResults"].contains($0)
    } == true
  }

  /// `limitedActionResults.limited_actions[].action`. Actions Roost does not offer are left out;
  /// nil when the object is not such a list.
  static func decode(_ value: JSONValue?) -> Set<PostLimitedAction>? {
    guard let actions = value?.at(["limited_actions"])?.arrayValue else { return nil }
    return Set(
      actions.compactMap { action in
        switch action.at(["action"])?.stringValue {
        case "Reply": .reply
        case "QuoteTweet": .quote
        case "Retweet": .repost
        case "Like": .like
        case "AddToBookmarks": .bookmark
        default: nil
        }
      })
  }
}
