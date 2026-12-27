import RoostIdentity

public nonisolated enum CommunityMediaIntent {
  public static func evidence(_ draft: Draft) -> [PostMediaEvidence]? {
    guard let target = draft.target.communityDestination, target.isValid,
      draft.threadID == nil, draft.poll == nil,
      PostMediaComposition.classify(draft.attachments) == .photoVideo
    else { return nil }
    return MixedMediaIntent.uploadedEvidence(draft.attachments)
  }
}

/// The observed tagged-photo, GIF and Post Video evidence a detail must reproduce.
public nonisolated enum IntentPostIntent {
  public static func supported(_ intent: DraftCreationIntent) -> Bool {
    intent != .plain
  }

  public static func media(_ draft: Draft) -> [PostMediaEvidence]? {
    switch draft.creationIntent {
    case .taggedPhotos:
      var result: [PostMediaEvidence] = []
      for attachment in draft.attachments {
        guard let upload = attachment.upload, !upload.mediaID.isEmpty else { return nil }
        guard attachment.contentType?.hasPrefix("image/") == true else { return nil }
        let alt = PhotoAltText.normalized(attachment.altText)
        if let alt {
          guard upload.altText == .confirmed(alt) else { return nil }
        }
        result.append(
          PostMediaEvidence(
            id: upload.mediaID, kind: .photo, altText: alt,
            taggedPeople: attachment.taggedUsers.map {
              $0.map { PostMediaTag(userID: $0.user.userID, username: $0.username) }
            }))
      }
      return (1...4).contains(result.count) ? result : nil
    case .remoteGif:
      guard let attachment = draft.remoteGif, let upload = attachment.upload,
        !upload.mediaID.isEmpty
      else { return nil }
      let alt = PhotoAltText.normalized(attachment.altText)
      guard let alt, upload.altText == .confirmed(alt) else { return nil }
      return [PostMediaEvidence(id: upload.mediaID, kind: .animatedGIF, altText: alt)]
    case .sourceVideo:
      return []
    case .plain:
      return nil
    }
  }
}
