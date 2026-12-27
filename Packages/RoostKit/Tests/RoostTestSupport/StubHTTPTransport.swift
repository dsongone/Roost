public import Foundation
public import RoostNetworking

/// Reusable deterministic HTTP transport test double for scripted responses and dynamic handlers.
public actor StubHTTPTransport: HTTPTransport {
  public typealias Handler = @Sendable (URLRequest, Int) async throws -> NetworkResponse

  private var scripted: [NetworkResponse] = []
  private var handler: Handler?

  public private(set) var sent: [URLRequest] = []

  public init() {}

  public init(handler: @escaping Handler) {
    self.handler = handler
  }

  public func append(_ response: NetworkResponse) {
    scripted.append(response)
  }

  public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    sent.append(request)
    if let handler {
      return try await handler(request, maximumBytes)
    }
    guard !scripted.isEmpty else { throw URLError(.cannotConnectToHost) }
    return scripted.removeFirst()
  }
}
