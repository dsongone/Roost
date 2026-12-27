import Foundation
import RoostAppleBridges
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostUI

@MainActor final class SharedCollectionResources {
  let adapters: CollectionBackendAdapters
  let listBannerFiles: ListBannerFileJournal
  let listBannerCleanupFailed: @MainActor () -> Bool
  let customTimelineSources: CustomTimelineSourceStore
  let reader: TimelineReader

  init(
    adapters: CollectionBackendAdapters,
    listBannerFiles: ListBannerFileJournal,
    listBannerCleanupFailed: @escaping @MainActor () -> Bool,
    customTimelineSources: CustomTimelineSourceStore,
    reader: TimelineReader
  ) {
    self.adapters = adapters
    self.listBannerFiles = listBannerFiles
    self.listBannerCleanupFailed = listBannerCleanupFailed
    self.customTimelineSources = customTimelineSources
    self.reader = reader
  }

  func makeServices(owner: AccountRef?) -> CollectionServices {
    CollectionServices(
      pinning: PinningModel(changer: adapters.pinning, owner: owner),
      listFollows: ListFollowModel(changer: adapters.listFollowing, owner: owner),
      listAppearance: ListAppearanceModel(
        muting: adapters.listMuting, banners: adapters.listBanners,
        files: listBannerFiles, fileCleanupFailed: listBannerCleanupFailed(), owner: owner),
      listManagement: ListManagementModel(manager: adapters.lists, reader: reader, owner: owner),
      memberships: CommunityMembershipModel(changer: adapters.membership, owner: owner),
      customTimelines: CustomTimelinesModel(
        store: customTimelineSources, previewer: adapters.customTimelinePreviewer,
        syntheticCandidates: adapters.syntheticSnifferCandidates, owner: owner))
  }
}

extension ReadingAssemblyCore {
  func makeSharedCollections(reading: SharedReadingResources) -> SharedCollectionResources {
    SharedCollectionResources(
      adapters: backend.makeCollectionAdapters(context: backendContext),
      listBannerFiles: listBannerFiles,
      listBannerCleanupFailed: { [weak self] in self?.listBannerCleanupFailed ?? false },
      customTimelineSources: customTimelineSources,
      reader: reading.reader)
  }
}
