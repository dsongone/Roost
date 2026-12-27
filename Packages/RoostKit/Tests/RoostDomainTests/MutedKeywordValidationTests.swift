import Foundation
import RoostDomain
import RoostIdentity
import Testing

struct MutedKeywordValidationTests {
  private let owner = AccountID(userID: "synthetic-muted-keyword")

  private func intent(
    _ keyword: String,
    surfaces: [MutedKeywordSurface] = [.homeTimeline],
    duration: MutedKeywordDuration? = .forever
  ) -> MutedKeywordIntent {
    MutedKeywordIntent(
      keyword: keyword, surfaces: surfaces, excludeFollowing: false, duration: duration)
  }

  @Test func allowsPlainWordsSingleEmojiZWJCompositeEmojiAnd140Characters() throws {
    try intent("spoiler").validate()
    try intent("🔥").validate()
    // ZWJ composite emoji contain U+200D (Unicode category Cf, not Cc).
    try intent("👩‍💻").validate()
    try intent("👨‍👩‍👧‍👦").validate()
    try intent("🏳️‍🌈").validate()
    try intent(String(repeating: "a", count: 140)).validate()
    try intent(String(repeating: "字", count: 140)).validate()
  }

  @Test func rejectsControlCharactersEmptyInput141CharactersAndDuplicateSurfaces() {
    for invalid in [
      "",
      "   \t\n",
      "bad\u{0000}word",
      "line1\nline2",
      "tab\there",
      "del\u{007F}char",
      "nel\u{0085}char",
      String(repeating: "a", count: 141),
    ] {
      #expect(throws: NotificationFilterError.malformed) {
        try intent(invalid).validate()
      }
    }
    #expect(throws: NotificationFilterError.malformed) {
      try intent("ok", surfaces: []).validate()
    }
    #expect(throws: NotificationFilterError.malformed) {
      try intent("ok", surfaces: [.homeTimeline, .homeTimeline]).validate()
    }
  }

  @Test func enforcesUTF8ByteLimitConsistentlyWithRequestValidation() throws {
    // One base scalar ("é" -> 2 UTF-8 bytes) plus 8,191 combining acute accents (2 bytes each)
    // is 1 Swift Character and exactly 16,384 UTF-8 bytes.
    let atLimit = "\u{00E9}" + String(repeating: "\u{0301}", count: 8_191)
    #expect(atLimit.count == 1)
    #expect(atLimit.utf8.count == 16_384)
    try intent(atLimit).validate()

    // One additional combining mark pushes it to 16,386 UTF-8 bytes while staying 1 Character.
    let overLimit = atLimit + "\u{0301}"
    #expect(overLimit.count == 1)
    #expect(overLimit.utf8.count == 16_386)
    #expect(throws: NotificationFilterError.malformed) {
      try intent(overLimit).validate()
    }
  }

  @Test func persistedReceiptsWithZWJKeywordsRemainDecodableAndValid() throws {
    let receipt = MutedKeywordReceipt(
      owner: owner, operation: .create, intent: intent("👩‍💻"), oldID: nil)
    let encoded = try JSONEncoder().encode(receipt)
    let decoded = try JSONDecoder().decode(MutedKeywordReceipt.self, from: encoded)
    #expect(decoded == receipt)
    #expect(decoded.valid)
  }
}
