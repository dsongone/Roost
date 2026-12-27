public import RoostContracts
public import RoostDomain

extension PostUploadAvailability {
  public static let reviewed: PostUploadAvailability = ServiceCapabilities.live.uploads
}

extension ServiceCapabilities {
  public init(mode: BackendMode, reviewed: [ReviewedEndpoint] = EndpointRegistry.bundled.reviewed) {
    let records = Set(reviewed.map(\.id))
    func enabled(_ ids: [EndpointID]) -> Bool { ids.allSatisfy { records.contains($0.rawValue) } }
    let live = mode.isLive
    func feature(_ ids: [EndpointID]) -> Bool { live && enabled(ids) }
    func planned(_ ids: [PlannedEndpointID]) -> Bool {
      live && ids.allSatisfy { records.contains($0.rawValue) }
    }
    let threadMixed = live && enabled([.xgql317Web9, .xgql317Web10])
    self.init(
      mode: mode,
      canPublish: feature([.xgql317Web12]),
      canReadEditHistory: feature([.rweb043Web1]),
      canReadPostQuotes: feature([.xgql398Web2]),
      canReadPostReposts: feature([.rweb044Web1]),
      canReadOwnPostLikes: feature([.rweb045Web1]),
      canReadOwnLikes: feature([.rweb040Web1]),
      canReadProfileArticles: feature([.rweb041Web1]),
      canReadProfileReposts: feature([.rweb075Web1]),
      canVote: feature([.xCard01Web1]),
      canPinTimelines: feature([.xgql378Web1, .xgql154Web1]),
      canFollowLists: feature([.rweb013Web1, .rweb014Web1]),
      canJoinCommunities: feature([.rweb016Web1, .rweb017Web1]),
      managesLists: feature([
        .rweb027Web1, .rweb028Web1, .rweb029Web1, .rweb030Web1,
        .rweb031Web1, .rweb032Web1, .rweb012Web1,
      ]),
      canChangeUser: feature([
        .xRest05Web1, .xRest06Web1, .xRest07Web1, .xRest08Web1,
      ]),
      canEditProfile: feature([.xRest02Web1, .xgql439Web2]),
      profileAvatar: feature([.xMedia01Web8, .xRest03Web1]),
      profileBanner: feature([.xMedia01Web9, .xRest04Web1]),
      profileBannerRemoval: feature([.rweb042Web1]),
      replyPermissions: feature([.rweb033Web1, .rweb034Web2, .rweb035Web1, .xgql440Web1]),
      contentDisclosures: feature([.xgql118Web1, .xgql119Web1, .xgql440Web1]),
      profilePostPins: feature([.xgql379Web1, .xgql153Web1, .xgql438Web1, .xgql440Web1]),
      hiddenReplies: feature([.rweb038Web1, .rweb039Web1, .xgql373Web1, .xgql440Web1]),
      canReportPosts: feature([.xgql440Web1]),
      canUseChat: planned([.xgql175Web1, .xgql215Web1, .xgql372Web1]),
      canListenSpaces: false,
      mediaPolicy: PostMediaPolicy(
        newPostMaximum: feature([.xgql317Web6]) ? 4 : (feature([.xgql317Web4]) ? 2 : 0),
        replyMaximum: feature([.xgql317Web8]) ? 4 : 0,
        quoteMaximum: feature([.xgql317Web7]) ? 4 : 0,
        communityMaximum: planned([.xgql317Web11]) ? 4 : 0),
      threadMediaPolicy: PostMediaPolicy(
        newPostMaximum: threadMixed ? 4 : 0, replyMaximum: threadMixed ? 4 : 0, quoteMaximum: 0),
      uploads: PostUploadAvailability(
        gif: enabled([.xMedia01Web2, .xMedia01Web3]),
        video: enabled([.xMedia01Web6, .xMedia01Web3])))
  }

  public static var live: Self { Self(mode: .live) }
}
