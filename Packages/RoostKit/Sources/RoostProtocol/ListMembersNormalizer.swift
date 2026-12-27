public import RoostDomain
public import RoostIdentity

/// A member's user ID never becomes the list's subject. Refreshes replace the visible
/// directory and cursors remain confined to this list in the viewing account's query.
public enum ListMembersNormalizer {
  public static func cursorContext(list: String) -> String { "list-members:" + list }

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard context.query.timeline == .listMembers, let list = context.query.owner,
      !list.isEmpty, context.query.child == nil, context.query.filter.isEmpty
    else { throw NormalizationError.unexpectedIdentity }
    if let actual = response.at(["list", "id_str"])?.stringValue, actual != list {
      throw NormalizationError.unexpectedIdentity
    }
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    return batch.asSnapshot(
      cursors: batch.patch.cursors.rebinding(context: cursorContext(list: list)))
  }
}
