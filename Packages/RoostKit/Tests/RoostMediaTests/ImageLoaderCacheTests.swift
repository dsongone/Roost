import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import Testing

private let onePixelPNG = Data(
  base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
)!

private actor StubImageTransport: HTTPTransport {
  private(set) var requestCount = 0

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }

  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    requestCount += 1
    let url = try #require(request.url)
    return NetworkResponse(
      url: url, status: 200,
      headers: ["Content-Type": "image/png", "Cache-Control": "public, max-age=3600"],
      body: onePixelPNG)
  }
}

private actor ControlledByteCache: MediaByteCaching {
  enum StoreBehavior: Sendable {
    case immediate
    case fail
    case pause
  }

  private var stored: [MediaByteKey: MediaCachedBytes] = [:]
  private var behavior: StoreBehavior
  private var storeEntered = false
  private var storeReleased = false
  private var failOnRelease = false
  private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  init(behavior: StoreBehavior = .immediate) {
    self.behavior = behavior
  }

  func load(_ key: MediaByteKey, owner: AccountRef?) async throws -> MediaCachedBytes? {
    stored[key]
  }

  func store(_ data: Data, for key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?)
    async throws -> MediaCachedBytes
  {
    switch behavior {
    case .immediate:
      let entry = MediaCachedBytes(
        data: data, expiresAt: maxAge.map { Date().addingTimeInterval($0) } ?? .distantFuture)
      stored[key] = entry
      return entry
    case .fail:
      throw ImageLoadError.unavailable
    case .pause:
      storeEntered = true
      for waiter in arrivalWaiters { waiter.resume() }
      arrivalWaiters.removeAll()
      if !storeReleased {
        await withCheckedContinuation { releaseWaiters.append($0) }
      }
      if failOnRelease { throw ImageLoadError.unavailable }
      let entry = MediaCachedBytes(
        data: data, expiresAt: maxAge.map { Date().addingTimeInterval($0) } ?? .distantFuture)
      stored[key] = entry
      return entry
    }
  }

  func remove(_ key: MediaByteKey, owner: AccountRef?) async throws {
    stored.removeValue(forKey: key)
  }

  func waitForStoreEntry() async {
    guard !storeEntered else { return }
    await withCheckedContinuation { arrivalWaiters.append($0) }
  }

  func releaseStore(fail: Bool = false) {
    failOnRelease = fail
    storeReleased = true
    for waiter in releaseWaiters { waiter.resume() }
    releaseWaiters.removeAll()
  }
}

struct ImageLoaderCacheTests {
  private let wifi = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false, connection: .wifi)

  private func makeRequest(
    _ rawURL: String = "https://pbs.twimg.com/media/SYNTHETIC_HIT?format=png&name=orig"
  )
    throws -> ImageRequest
  {
    ImageRequest(
      resource: try ImageVariantResolver.resolve(#require(URL(string: rawURL))),
      preference: .explicit(.medium),
      environment: wifi,
      maximumDimension: 256)
  }

  @Test func settledMemoryHitServesFromMemoryWithoutRefetching() async throws {
    let transport = StubImageTransport()
    let cache = ControlledByteCache(behavior: .immediate)
    let loader = try ImageLoader(transport: transport, cache: cache)
    let request = try makeRequest()

    let first = try await loader.load(request)
    #expect(first.source == .network)
    #expect(!first.isStale)
    await loader.waitForCacheWrites()

    let second = try await loader.load(request)
    #expect(second.source == .memory)
    #expect(!second.isStale)
    #expect(await transport.requestCount == 1)
  }

  @Test func pendingCacheWriteIsReusedWhileInFlightAndDroppedAfterFailure() async throws {
    let transport = StubImageTransport()
    let cache = ControlledByteCache(behavior: .pause)
    // `memoryBytes: 0` bypasses NSCache so memory hits come strictly from PendingCacheWrite.
    let loader = try ImageLoader(
      transport: transport, cache: cache, limits: ImageLimits(memoryBytes: 0))
    let request = try makeRequest()

    let first = try await loader.load(request)
    #expect(first.source == .network)
    await cache.waitForStoreEntry()

    // While the disk write is still pending, reuse succeeds from PendingCacheWrite.
    let hit = try await loader.load(request)
    #expect(hit.source == .memory)
    #expect(await transport.requestCount == 1)

    // Once the disk write fails, the failed pending write is no longer reused.
    await cache.releaseStore(fail: true)
    await loader.waitForCacheWrites()

    let afterFailure = try await loader.load(request)
    #expect(afterFailure.source == .network)
    #expect(await transport.requestCount == 2)
  }
}
