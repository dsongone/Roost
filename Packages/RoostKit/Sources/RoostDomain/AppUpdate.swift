public import Foundation

/// Parsed dot-separated version for comparing the installed build against GitHub Releases.
public nonisolated struct AppVersion: Sendable, Hashable, Comparable {
  public let core: [Int]
  public let prerelease: [String]
  public let raw: String

  public init?(_ string: String) {
    var trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.first == "v" || trimmed.first == "V" {
      trimmed.removeFirst()
    }
    guard !trimmed.isEmpty else { return nil }
    let withoutBuild =
      trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
      .first.map(String.init) ?? trimmed
    let pieces = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    let corePart = String(pieces[0])
    let coreStrings = corePart.split(separator: ".", omittingEmptySubsequences: false)
    guard !coreStrings.isEmpty, coreStrings.count <= 6 else { return nil }
    var numbers: [Int] = []
    numbers.reserveCapacity(coreStrings.count)
    for segment in coreStrings {
      guard !segment.isEmpty, segment.allSatisfy(\.isASCII), segment.allSatisfy(\.isNumber),
        let value = Int(segment), value >= 0
      else { return nil }
      numbers.append(value)
    }
    let prereleaseIdentifiers: [String]
    if pieces.count == 2 {
      let rawIdentifiers = pieces[1].split(separator: ".", omittingEmptySubsequences: false)
      guard !rawIdentifiers.isEmpty, rawIdentifiers.allSatisfy({ !$0.isEmpty }) else { return nil }
      prereleaseIdentifiers = rawIdentifiers.map(String.init)
    } else {
      prereleaseIdentifiers = []
    }
    self.core = numbers
    self.prerelease = prereleaseIdentifiers
    self.raw = withoutBuild
  }

  private enum PrereleaseIdentifier: Hashable, Comparable {
    /// Unsigned ASCII decimal digits normalized with leading zeros removed (`"0"` for zero).
    case numeric(String)
    case text(String)

    init(_ raw: String) {
      if !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }) {
        let stripped = raw.drop(while: { $0 == "0" })
        self = .numeric(stripped.isEmpty ? "0" : String(stripped))
      } else {
        self = .text(raw)
      }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
      switch (lhs, rhs) {
      case (.numeric(let l), .numeric(let r)):
        l.utf8.count != r.utf8.count ? l.utf8.count < r.utf8.count : l < r
      case (.numeric, .text):
        true
      case (.text, .numeric):
        false
      case (.text(let l), .text(let r)):
        l < r
      }
    }
  }

  public var displayTag: String { "V" + raw }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.normalizedCore == rhs.normalizedCore
      && lhs.normalizedPrerelease == rhs.normalizedPrerelease
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(normalizedCore)
    hasher.combine(normalizedPrerelease)
  }

  public static func < (lhs: Self, rhs: Self) -> Bool {
    let count = max(lhs.core.count, rhs.core.count)
    for index in 0..<count {
      let left = index < lhs.core.count ? lhs.core[index] : 0
      let right = index < rhs.core.count ? rhs.core[index] : 0
      if left != right { return left < right }
    }
    let leftPre = lhs.normalizedPrerelease
    let rightPre = rhs.normalizedPrerelease
    switch (leftPre.isEmpty, rightPre.isEmpty) {
    case (true, true): return false
    case (true, false): return false
    case (false, true): return true
    case (false, false):
      let shared = min(leftPre.count, rightPre.count)
      for index in 0..<shared {
        if leftPre[index] != rightPre[index] {
          return leftPre[index] < rightPre[index]
        }
      }
      return leftPre.count < rightPre.count
    }
  }

  private var normalizedCore: [Int] {
    var trimmed = core
    while trimmed.count > 1, trimmed.last == 0 {
      trimmed.removeLast()
    }
    return trimmed
  }

  private var normalizedPrerelease: [PrereleaseIdentifier] {
    prerelease.map(PrereleaseIdentifier.init)
  }
}

/// Verified metadata for a newer public release on GitHub.
public nonisolated struct AppReleaseInfo: Sendable, Equatable {
  public let version: AppVersion
  public let tagName: String
  public let releaseURL: URL
  public let title: String?

  public init(version: AppVersion, tagName: String, releaseURL: URL, title: String? = nil) {
    self.version = version
    self.tagName = tagName
    self.releaseURL = releaseURL
    self.title = title
  }
}

public nonisolated enum AppUpdateFailure: Error, Sendable, Equatable {
  case noRelease
  case rateLimited
  case network
  case unexpectedResponse
  case cancelled
}

public nonisolated enum AppUpdateCheckOutcome: Sendable, Equatable {
  case upToDate(currentVersion: String)
  case updateAvailable(AppReleaseInfo)
  case failed(AppUpdateFailure)
}

public nonisolated enum AppUpdateMetadata {
  public static let repositoryOwner = "yescomputer"
  public static let repositoryName = "Roost"
  public static let repositoryURL = URL(string: "https://github.com/yescomputer/Roost")!
  /// The bug form with its `version` and `os` fields filled in; the names are the field ids in
  /// `.github/ISSUE_TEMPLATE/bug_report.yml`.
  public static func bugReportURL(version: String, system: String) -> URL {
    repositoryURL.appending(path: "issues/new").appending(queryItems: [
      URLQueryItem(name: "template", value: "bug_report.yml"),
      URLQueryItem(name: "version", value: version),
      URLQueryItem(name: "os", value: system),
    ])
  }

  public static func currentVersion(from bundle: Bundle = .main) -> String {
    let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? "1.0.0" : trimmed
  }

  public static func currentBuild(from bundle: Bundle = .main) -> String? {
    let raw = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }
}
