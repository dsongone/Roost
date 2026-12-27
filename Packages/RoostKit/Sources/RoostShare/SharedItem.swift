public import Foundation

/// A file another app shared, copied into its inbox item's own directory.
public struct SharedAttachment: Sendable, Equatable, Codable {
  public let fileName: String
  /// A uniform type identifier, such as public.jpeg.
  public let typeIdentifier: String
  public let byteCount: Int
  public init(fileName: String, typeIdentifier: String, byteCount: Int) {
    self.fileName = fileName
    self.typeIdentifier = typeIdentifier
    self.byteCount = byteCount
  }
}

/// Where a saved share should be handed off when the main app imports it.
/// Shares never post or send automatically; the main app only creates a draft or prefills a reply.
public enum ShareDestination: Sendable, Equatable, Hashable, Codable {
  case draft
  case message(conversationID: String?)

  /// Keeps only a single opaque conversation identifier segment without path separators or controls.
  public static func sanitizedConversationID(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 256,
      !trimmed.contains("/"), !trimmed.contains("\\"), trimmed != ".", trimmed != "..",
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    return trimmed
  }
}

/// What another app handed to Roost's share sheet. The extension leaves it in the shared inbox
/// without knowing any account; the app turns it into a draft or prefills a message for the
/// account active when the item is imported.
public struct SharedItem: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let createdAt: Date
  public let text: String
  /// An http or https link; other schemes are never kept.
  public let link: URL?
  public let attachments: [SharedAttachment]
  public let destination: ShareDestination
  public init(
    id: UUID, createdAt: Date, text: String, link: URL?, attachments: [SharedAttachment],
    destination: ShareDestination = .draft
  ) {
    self.id = id
    self.createdAt = createdAt
    self.text = text
    self.link = link
    self.attachments = attachments
    self.destination = destination
  }

  /// The draft's text: the shared text, then the link unless the text already contains it as a
  /// complete URL.
  public var draftText: String {
    guard let link, !Self.containsExactLink(link.absoluteString, in: text) else { return text }
    return text.isEmpty ? link.absoluteString : text + "\n" + link.absoluteString
  }

  private static func containsExactLink(_ target: String, in text: String) -> Bool {
    guard !target.isEmpty, !text.isEmpty else { return false }
    let scalars = text.unicodeScalars
    var index = scalars.startIndex
    while index < scalars.endIndex {
      guard startsWithHTTPScheme(in: scalars, at: index),
        isValidLinkStartBoundary(in: scalars, at: index)
      else {
        scalars.formIndex(after: &index)
        continue
      }
      var end = index
      while end < scalars.endIndex, isURLScalar(scalars[end]) {
        scalars.formIndex(after: &end)
      }
      if matchesExtractedToken(scalars[index..<end], target: target) {
        return true
      }
      index = end
    }
    return false
  }

  private static func startsWithHTTPScheme(
    in scalars: String.UnicodeScalarView, at start: String.Index
  ) -> Bool {
    let slice = scalars[start...]
    return hasASCIIPrefix(slice, "http://") || hasASCIIPrefix(slice, "https://")
  }

  private static func hasASCIIPrefix(
    _ scalars: Substring.UnicodeScalarView, _ prefix: String
  ) -> Bool {
    var cursor = scalars.startIndex
    for expected in prefix.unicodeScalars {
      guard cursor < scalars.endIndex else { return false }
      var actual = scalars[cursor].value
      if actual >= 65 && actual <= 90 { actual += 32 }
      guard actual == expected.value else { return false }
      scalars.formIndex(after: &cursor)
    }
    return true
  }

  private static func isValidLinkStartBoundary(
    in scalars: String.UnicodeScalarView, at start: String.Index
  ) -> Bool {
    guard start > scalars.startIndex else { return true }
    let prev = scalars[scalars.index(before: start)].value
    let isASCIILetter = (65...90).contains(prev) || (97...122).contains(prev)
    let isASCIIDigit = (48...57).contains(prev)
    // Reject scheme, path, and query joiners (+ - . / = ? & % # _) immediately preceding http(s)://
    let isJoiner =
      prev == 43 || prev == 45 || prev == 46 || prev == 47 || prev == 61 || prev == 63
      || prev == 38 || prev == 37 || prev == 35 || prev == 95
    return !(isASCIILetter || isASCIIDigit || isJoiner)
  }

  private static func isURLScalar(_ scalar: UnicodeScalar) -> Bool {
    let value = scalar.value
    guard value >= 0x21 && value <= 0x7E else { return false }
    switch value {
    case 0x22, 0x3C, 0x3E, 0x5C, 0x5E, 0x60, 0x7B, 0x7C, 0x7D:
      return false
    default:
      return true
    }
  }

  private static func matchesExtractedToken(
    _ token: Substring.UnicodeScalarView, target: String
  ) -> Bool {
    var end = token.endIndex
    while end > token.startIndex {
      if String(token[token.startIndex..<end]) == target { return true }
      let lastIndex = token.index(before: end)
      switch token[lastIndex].value {
      case 0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F, 0x27:  // . , ; : ! ? '
        end = lastIndex
      case 0x29:  // )
        let slice = token[token.startIndex..<end]
        let opens = slice.count(where: { $0.value == 0x28 })
        let closes = slice.count(where: { $0.value == 0x29 })
        guard closes > opens else { return false }
        end = lastIndex
      case 0x5D:  // ]
        let slice = token[token.startIndex..<end]
        let opens = slice.count(where: { $0.value == 0x5B })
        let closes = slice.count(where: { $0.value == 0x5D })
        guard closes > opens else { return false }
        end = lastIndex
      default:
        return false
      }
    }
    return false
  }
}

/// An inbox entry saved by a newer build. It is kept untouched so that build can import it.
public struct UnsupportedSharedItem: Sendable, Equatable {
  public let id: UUID
  public let version: Int
}

public struct SharedItemBatch: Sendable, Equatable {
  /// Oldest first.
  public let items: [SharedItem]
  public let unsupported: [UnsupportedSharedItem]
  /// Entries that could not be read and were removed.
  public let discarded: Int
}

/// The inbox entry format. Version 1 is the only one this build writes and reads.
struct SharedItemManifest: Codable {
  var version: Int
  var createdAt: Date
  var text: String
  var link: URL?
  var attachments: [SharedAttachment]
  /// Optional for backward compatibility with v1 entries written before message handoff existed.
  var destination: ShareDestination? = nil
}

struct SharedItemVersion: Decodable {
  var version: Int
}
