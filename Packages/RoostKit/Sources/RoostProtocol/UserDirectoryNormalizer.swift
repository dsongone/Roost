import Foundation
public import RoostDomain
public import RoostIdentity

/// People and pagination belong to one requested user and one viewing account's directory.
public enum UserDirectoryNormalizer {
  public static func cursorContext(user: String, directory: String) -> String {
    "profile-directory:" + directory + ":user:" + user
  }

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard context.query.timeline == .userDirectory, let user = context.query.owner,
      !user.isEmpty, let directory = context.query.child,
      ["followers", "following", "verified", "known"].contains(directory)
    else { throw NormalizationError.unexpectedIdentity }
    // Observed roots do not state the requested user's ID. When supplied, it must match;
    // absence does not make a directory member's ID the directory owner.
    if let actual = response.at(["user", "result", "rest_id"])?.stringValue, actual != user {
      throw NormalizationError.unexpectedIdentity
    }
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    return batch.asSnapshot(
      cursors: batch.patch.cursors.rebinding(
        context: cursorContext(user: user, directory: directory)))
  }
}
