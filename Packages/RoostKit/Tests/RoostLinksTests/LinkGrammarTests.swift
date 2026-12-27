import Foundation
import RoostLinks
import RoostTestSupport
import Testing

struct LinkGrammarTests {
  @Test(arguments: [
    "https://x.com.evil.invalid/a/status/1", "https://x.com@evil.invalid/a/status/1",
    "https://reader:password@x.com/a/status/1", "https://x.com:8443/a/status/1",
    "file:///a/status/1", "javascript:alert(1)", "roost://post/1",
    "https://x.com/messages/compose", "https://x.com/i/chat/pin", "https://x.com/i/spaces/create",
    "https://x.com/intent/post",
    "https://x.com/a%2Fb/status/1", "https://x.com/a/status/%0A",
    "https://x.com/a/status/1/photo/0", "https://x.com/a/status/1/unknown/1",
    "https://x.com/search?q=one&q=two", "https://x.com/a/status/1/extra",
    "https://x.com/search?q=", "https://x.com/search?q=%20",
  ])
  func unsupportedOrAmbiguousLinksAreRejected(_ value: String) throws {
    #expect(LinkGrammar.openingURL(for: try #require(URL(string: value))) == nil)
  }

  @Test func sharedOpeningRouteCorpusMatchesSafariActionMapping() throws {
    let corpus = try OpeningRouteCorpus.load()
    #expect(corpus.count >= 40)
    for item in corpus {
      let url = try #require(URL(string: item.url))
      #expect(LinkGrammar.openingURL(for: url)?.absoluteString == item.openingLink)
    }
  }

  @Test func liveOpeningURLFiltersUnavailableLiveSurfacesViaLinkAvailability() throws {
    let post = try #require(URL(string: "https://x.com/reader/status/123"))
    #expect(LinkGrammar.liveOpeningURL(for: post)?.absoluteString == "roost://post/123")
    for unavailable in [
      "https://x.com/messages",
      "https://x.com/i/chat/group-opaque",
      "https://x.com/i/spaces/1vOGwMNP",
      "https://x.com/i/broadcasts/1ZkJzQWP",
    ] {
      let url = try #require(URL(string: unavailable))
      #expect(LinkGrammar.openingURL(for: url) != nil)
      #expect(LinkGrammar.liveOpeningURL(for: url) == nil)
    }
  }

  @Test func percentEncodedHostsAreRejectedWhileIDNsRemainAllowed() throws {
    for encoded in [
      "https://%78.com/user/status/1",
      "https://%65xample.invalid/p",
      "https://%65xample.com:443/a",
    ] {
      #expect(SafeTextURL.parse(encoded) == nil)
      let url = try #require(URL(string: encoded))
      #expect(LinkGrammar.parse(url) == .unsupported)
      #expect(LinkGrammar.openingURL(for: url) == nil)
    }
    let encodedNative = try #require(URL(string: "roost://%68ome"))
    #expect(LinkGrammar.parse(encodedNative) == .unsupported)

    for idn in [
      "https://例え.テスト/path",
      "https://例え.テスト:443/path",
      "https://xn--r8jz45g.xn--zckzah/path",
    ] {
      let parsed = try #require(SafeTextURL.parse(idn))
      #expect(LinkGrammar.parse(parsed) == .externalWeb(parsed))
    }
  }

  @Test func canonicalWebURLSupportsMixedCaseUsernamesAndRejectsReservedNames() throws {
    for username in ["SwiftLang", "Apple", "ABC_1", "alice"] {
      let url = try #require(LinkGrammar.canonicalWebURL(for: .username(username)))
      #expect(url.absoluteString == "https://x.com/\(username)")
      #expect(LinkGrammar.parse(url) == .target(.username(username.lowercased())))
    }
    for invalid in ["Home", "SETTINGS", "home", "bad/name", "too_long_handle_16", ""] {
      #expect(LinkGrammar.canonicalWebURL(for: .username(invalid)) == nil)
    }
  }

  @Test func oversizedAndInvalidExplicitPortsAreRejectedAcrossWebAndNativeLinks() throws {
    let port20 = String(repeating: "9", count: 20)
    let port24 = String(repeating: "9", count: 24)
    for valid in [
      "https://x.com/home",
      "https://x.com:1/home",
      "https://x.com:443/home",
      "https://x.com:65535/home",
      "https://[::1]/path",
      "https://[::1]:443/path",
    ] {
      #expect(SafeTextURL.parse(valid) != nil)
    }
    for rejected in [
      "https://x.com:/home",
      "https://x.com:0/home",
      "https://x.com:65536/home",
      "https://x.com:\(port20)/home",
      "https://x.com:\(port24)/home",
      "https://例え.テスト:\(port24)/path",
      "https://[::1]:65536/path",
      "https://[::1]:\(port24)/path",
    ] {
      #expect(SafeTextURL.parse(rejected) == nil)
    }
    for unsupported in [
      "https://x.com:0/home",
      "https://x.com:65536/home",
      "https://x.com:\(port20)/home",
      "https://x.com:\(port24)/home",
      "https://[::1]:\(port24)/path",
      "roost://home:443",
      "roost://home:",
      "roost://home:\(port20)",
      "roost://home:\(port24)",
    ] {
      let url = try #require(URL(string: unsupported))
      #expect(LinkGrammar.parse(url) == .unsupported)
      #expect(LinkGrammar.openingURL(for: url) == nil)
    }
    let defaultPort = try #require(URL(string: "https://x.com:443/home"))
    #expect(LinkGrammar.parse(defaultPort) == .target(.home))
    let customPort = try #require(URL(string: "https://x.com:8443/home"))
    #expect(LinkGrammar.parse(customPort) == .externalWeb(customPort))
    let ipv6 = try #require(URL(string: "https://[::1]/path"))
    #expect(LinkGrammar.parse(ipv6) == .externalWeb(ipv6))
    let nativeHome = try #require(URL(string: "roost://home"))
    #expect(LinkGrammar.parse(nativeHome) == .target(.home))
  }

  @Test func liveOpeningURLRejectsEncodedNativeURLsOver8192Bytes() throws {
    let normal = try #require(URL(string: "https://x.com/hashtag/swift"))
    #expect(LinkGrammar.liveOpeningURL(for: normal)?.absoluteString == "roost://search?q=%23swift")

    // "roost://search?q=%23" (20 bytes) + 2724 * "%26" (8172 bytes) == 8192 bytes.
    let exact8192 = try #require(
      URL(string: "https://x.com/hashtag/" + String(repeating: "&", count: 2724)))
    let opening8192 = try #require(LinkGrammar.liveOpeningURL(for: exact8192))
    #expect(opening8192.absoluteString.utf8.count == 8192)
    #expect(
      LinkGrammar.parse(opening8192)
        == .target(.search(query: "#" + String(repeating: "&", count: 2724), filter: nil)))

    let over8193 = try #require(
      URL(string: "https://x.com/hashtag/" + String(repeating: "&", count: 2724) + "a"))
    #expect(LinkGrammar.liveOpeningURL(for: over8193) == nil)
    #expect(LinkGrammar.openingURL(for: over8193) == nil)

    let over8195 = try #require(
      URL(string: "https://x.com/hashtag/" + String(repeating: "&", count: 2725)))
    #expect(LinkGrammar.liveOpeningURL(for: over8195) == nil)
  }
}
