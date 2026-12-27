import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostUI

/// Behaviour a reader met while walking through the app: what a page keeps, joins or says.
struct WalkthroughRegressionTests {
  private let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-me"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .home) }

  private func row(_ entry: String, posts: [String], pinned: Bool = false) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entry), pinned: pinned,
      children: posts.map { id in
        TimelineChildRow(
          id: entry + "-" + id,
          content: .post(
            PostRowModel(
              id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil,
              text: AttributedString(id), createdAt: nil, counts: [:], media: [], quote: nil,
              repostedBy: nil, article: nil, available: true)))
      }, occurrences: [])
  }

  @Test func aPostBesideTheConversationThatHoldsItIsShownOnce() {
    let options = ReadingProjectionOptions(deduplicate: false)
    // After an own reply: the conversation arrives above the post's plain row, or below it.
    for rows in [
      [row("talk", posts: ["a", "reply"]), row("plain", posts: ["a"]), row("b", posts: ["b"])],
      [row("plain", posts: ["a"]), row("talk", posts: ["a", "reply"]), row("b", posts: ["b"])],
    ] {
      let projection = ReadingProjection(rows, options: options)
      #expect(projection.rows.map(\.id.entryID) == ["talk", "b"])
      // A saved position on the plain row leads to the conversation.
      #expect(projection.aliases == ["plain": "talk"])
    }
    // Apart from each other, or pinned to a profile, both stay.
    let apart = [
      row("plain", posts: ["a"]), row("b", posts: ["b"]), row("talk", posts: ["a", "reply"]),
    ]
    #expect(ReadingProjection(apart, options: options).rows.count == 3)
    let pinned = [row("plain", posts: ["a"], pinned: true), row("talk", posts: ["a", "reply"])]
    #expect(ReadingProjection(pinned, options: options).rows.count == 2)
  }

  @Test func aSavedPlaceSurvivesTwoMerges() {
    let rows = [
      row("first", posts: ["a"]), row("talk", posts: ["a", "reply"]), row("b", posts: ["b"]),
      row("again", posts: ["a"]),
    ]
    let projection = ReadingProjection(rows, options: ReadingProjectionOptions(deduplicate: true))
    #expect(projection.rows.map(\.id.entryID) == ["talk", "b"])
    #expect(projection.aliases == ["first": "talk", "again": "talk"])
  }

  @Test func aTrendsQuotedNameGoesToTheExactPhrase() throws {
    let trend = SearchRefinement(typed: "\"Kyle Williams\"")
    #expect(trend.term.isEmpty && trend.exactPhrase == "Kyle Williams")
    #expect(try trend.query() == "\"Kyle Williams\"")
    let mixed = SearchRefinement(typed: "injury \"Kyle Williams\" today")
    #expect(mixed.term == "injury today" && mixed.exactPhrase == "Kyle Williams")
    // Anything but one whole phrase stays as typed.
    for text in ["plain words", "a\"b c\"d", "one \" quote", "\"a\" \"b\"", "\"\""] {
      let kept = SearchRefinement(typed: text)
      #expect(kept.term == text && kept.exactPhrase.isEmpty)
    }
  }

  @Test func aTypedSearchComesBackFromItsFieldsUnchanged() throws {
    let typed = "富士山 #photography from:nasa min_faves:500 since:2026-11-27 -rain"
    let draft = SearchRefinement(typed: typed)
    #expect(draft.term == "富士山" && draft.hashtags == "photography" && draft.exactPhrase.isEmpty)
    #expect(draft.author == "nasa" && draft.minimumLikes == "500" && draft.excludedWords == "rain")
    #expect(draft.sinceInput == "2026-11-27")
    let query = try draft.query()
    #expect(Set(query.split(separator: " ")) == Set(typed.split(separator: " ")))
    // Something no field holds keeps the whole search as typed, rather than losing that part.
    let kept = SearchRefinement(typed: "cats near:paris #photography")
    #expect(kept.term == "cats near:paris #photography" && kept.hashtags.isEmpty)
  }

  @Test func anExcerptEndsInTheTextNotInEmptyLines() {
    let text = AttributedString("  One.\n\nTwo.\nThree.\n\n")
    #expect(String(text.excerpt().characters) == "One.\u{2028}\u{2028}Two.\u{2028}Three.")
    #expect(
      String(text.excerpt(joiningBlankLines: true).characters)
        == "One.\u{2028}Two.\u{2028}Three.")
    var linked = AttributedString("a\n\nlink")
    let range = linked.range(of: "link")!
    linked[range].link = URL(string: "https://x.com")
    let kept = linked.excerpt()
    #expect(kept[kept.range(of: "link")!].link != nil)
    #expect(UserRowBio.preview(" ・ Photos\n\n   Tokyo ") == "・ Photos Tokyo")
  }

  @Test func anInvisibleNameGivesWayToTheUsername() {
    func name(_ value: String?) -> String? {
      TypeaheadUser(
        id: UserIdentity(userID: "1"), name: value, username: "someone", mediaTagging: nil)?.name
    }
    for blank in [nil, "", "  ", "\u{3164}", "\u{200B}\u{200D}", "\u{2800}"] {
      #expect(name(blank) == "someone")
    }
    #expect(name(" Ada ") == "Ada" && name("🌿") == "🌿")
  }

  @Test func howAnAccountConnectsReadsInTheReadersLanguage() {
    let locale = Locale(identifier: "zh-Hans")
    #expect(ProfileRegionFormat.source("United States App Store", locale: locale).contains("美国"))
    #expect(ProfileRegionFormat.source("Japan Android App", locale: locale).contains("日本"))
    #expect(ProfileRegionFormat.source("Something new", locale: locale) == "Something new")
    #expect(ProfileRegionFormat.source(" App Store", locale: locale) == " App Store")
  }

  @Test func aConversationMuteSaysHowItWent() {
    func kind(_ muted: Bool, _ outcome: PostActionOutcome) -> PostResultNotice.Kind {
      PostResultNotice(mute: .init(muted: muted, outcome: outcome), owner: owner, tab: .home).kind
    }
    #expect(kind(true, .confirmed(.ack)) == .conversationMuted)
    #expect(kind(false, .confirmed(.ack)) == .conversationUnmuted)
    #expect(kind(true, .refused([])) == .conversationMuteFailed)
    #expect(kind(true, .notSent(.offline)) == .conversationMuteFailed)
    #expect(kind(true, .unknown) == .conversationMuteUnknown)
  }

  @Test func anEntityKeepsOneColour() {
    #expect(EntityIcon.color("1471580197908586507") == EntityIcon.color("1471580197908586507"))
    #expect(EntityIcon.color(nil) == nil && EntityIcon.color("") == nil)
  }

  @Test func aRefusedSearchNamesItsField() {
    var draft = SearchRefinement(term: "fine")
    draft.excludedWords = "bad\"quote"
    #expect(draft.field(of: .invalidLiteral) == .excludedWords)
    draft.excludedWords = ""
    draft.recipient = "not a name!"
    #expect(draft.field(of: .invalidAuthor) == .recipient)
    draft.recipient = ""
    draft.minimumLikes = "many"
    #expect(draft.field(of: .invalidNumber) == .minimumLikes)
    #expect(draft.field(of: .empty) == nil)
  }

  @Test func aClosedDrawerLeavesALandscapeScreen() {
    func shift(_ offset: CGFloat, inset: CGFloat) -> CGFloat {
      ReadingDrawerLayout.drawerShift(offset: offset, width: 320, leadingInset: inset)
    }
    #expect(shift(0, inset: 62) == -382)
    #expect(shift(320, inset: 62) == 0)
    #expect(shift(100, inset: 0) == -220)
  }

  @Test func aReplacementRowClearsThePinnedControls() {
    let id = TimelineListItemID.publishedReplyNotice(PostIdentity(postID: "r"))
    let plain = TimelineVisualAnchor(itemID: id, intraRowOffset: 0)
    typealias Policy = TimelineStickySectionPolicy
    #expect(Policy.placement(of: plain, stickyHeight: 60, isFirstRow: true) == .top)
    #expect(
      Policy.placement(of: plain, stickyHeight: 60, isFirstRow: false)
        == .anchor(TimelineVisualAnchor(itemID: id, intraRowOffset: -60)))
    #expect(Policy.placement(of: plain, stickyHeight: 0, isFirstRow: true) == .anchor(plain))
  }

  @Test func aHistoryPreviewHasNoBlankLines() {
    #expect(HistorySummaryText.preview("One\n\n \nTwo\n\n") == "One\nTwo")
    #expect(HistorySummaryText.preview("Only") == "Only")
  }

  @Test func aSearchPromptIsNotShownAsLostContent() async throws {
    let search = QueryIdentity(account: owner.id, timeline: .search, filter: "SwiftUI")
    let store = TimelineStore()
    let page = try await store.bind(slotID: UUID(), query: search, account: owner)
    let ticket = try await store.begin(.refresh, binding: page)
    let entries = ["TimelinePrompt", "TimelineFrame", "TimelineSomethingNew"].enumerated().map {
      TimelineEntry(
        id: EntryIdentity(query: search, entryID: "\($0)"),
        sortIndex: "\(9 - $0)",
        content: .item(.unknown(rawType: $1, link: nil)))
    }
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: search, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let rows = try await TimelineProjector().project(store.snapshot(page))
    // An unnamed new kind still says that something is missing.
    #expect(rows.map(\.id.entryID) == ["2"])
  }

  @Test func aPostWithLimitedActionsKeepsItsTextAndClosesOnlyThose() async throws {
    let id = PostIdentity(postID: "p")
    let author = UserIdentity(userID: "author")
    let store = TimelineStore()
    func commit(_ limits: Set<PostLimitedAction>, _ page: TimelineBinding) async throws {
      let ticket = try await store.begin(.refresh, binding: page)
      var post = PostPatch(id: id)
      post.author = .value(author)
      post.content = .value(
        .plain(TextDocument(rawText: "Body", textRevision: "r", indexUnit: .utf16)))
      post.counts[.replies] = .value(3)
      var user = UserPatch(id: author, fetchedAt: Date())
      user.name = .value("Author")
      user.username = .value("author")
      var viewer = PostViewerPatch(
        account: owner.id, post: id, fields: [.liked: .value(true)], visibility: .value(.visible))
      viewer.limitedActions = .value(limits)
      var delta = EntityDelta()
      delta.posts = [post]
      delta.users = [user]
      delta.postViewers = [viewer]
      try await store.commit(
        NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: query, direction: .refresh,
            instructions: [
              .add([
                TimelineEntry(
                  id: EntryIdentity(query: query, entryID: "e"), sortIndex: "1",
                  content: .item(.post(.present(id), repost: nil)))
              ])
            ], cursors: [:]), issues: []), ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
    }
    func shown(_ snapshot: TimelineSnapshot) async throws -> PostRowModel {
      let rows = try await TimelineProjector().project(snapshot)
      guard case .post(let post)? = rows.first?.children.first?.content else {
        throw CancellationError()
      }
      return post
    }
    func actions(_ post: PostRowModel) -> [PostActionBar.ResolvedAction] {
      PostActionBar.resolveActions(
        for: post, arrangement: .defaultValue, canCompose: true, canInteract: true,
        countForAction: { _ in 1 })
    }
    let page = try await store.bind(slotID: UUID(), query: query, account: owner)
    try await commit([.reply, .like, .bookmark], page)
    let snapshot = try await store.snapshot(page)
    let limited = try await shown(snapshot)
    #expect(limited.available && limited.text.map { String($0.characters) } == "Body")
    #expect(PostReplyTarget.resolve(limited, canCompose: true) == nil)
    #expect(actions(limited).contains(.replyCount(3)))
    #expect(actions(limited).contains(.countOnly(.bookmark, count: 1)))
    // A like already given can still be taken back; nothing else is closed.
    #expect(actions(limited).contains(.interactive(.like, count: 1)))
    #expect(actions(limited).contains(.interactive(.repost, count: 1)))

    // A saved page keeps the limits, and a later complete post lifts them.
    let archive = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONEncoder().encode(TimelineArchive(snapshot: snapshot)))
    let restored = TimelineStore()
    let restoredPage = try await restored.bind(slotID: UUID(), query: query, account: owner)
    try await restored.replay(archive, ticket: restored.beginReplay(restoredPage))
    #expect(try await shown(restored.snapshot(restoredPage)).isLimited(.reply))
    try await commit([], page)
    #expect(try await !shown(store.snapshot(page)).isLimited(.reply))
  }

  @Test func aTranslationKeepsALinkItsServiceDropped() {
    func link(_ raw: String, _ address: String, attached: Bool = false) -> TextEntity {
      TextEntity(
        range: TextOffsets(0, 0), kind: .url, textRevision: "r", rawURL: raw,
        expandedURL: "https://" + address, display: address, associatedAttachment: attached)
    }
    let original = TextDocument(
      rawText: "Read more: https://t.co/one https://t.co/card", textRevision: "r",
      indexUnit: .utf16,
      entities: [
        link("https://t.co/one", "forbes.com/a"),
        // Its card shows below the post, so the text never repeats it.
        link("https://t.co/card", "example.com/b", attached: true),
        // An Article links words; no address is spelled out to be lost.
        link("the words", "example.com/c"),
      ])
    func shown(_ text: String, _ provider: String) -> AttributedString {
      RoostDomain.Translation(
        sourceRevision: "r", text: text, detectedSource: "en", provider: provider
      ).rendered(original: original)
    }
    for provider in [RoostDomain.Translation.stratoProvider, RoostDomain.Translation.xProvider] {
      let restored = shown("阅读更多：", provider)
      #expect(String(restored.characters) == "阅读更多： forbes.com/a", "\(provider)")
      #expect(restored.runs.contains { $0.link != nil })
      #expect(String(shown("更多 https://t.co/one", provider).characters) == "更多 forbes.com/a")
      // Written out by the service in another form, it is not repeated.
      #expect(!String(shown("见 forbes.com/a 。", provider).characters).hasSuffix("forbes.com/a"))
    }
  }

  @Test func aTranslationLinksTheOriginalsHashtagsBesideHanText() {
    let source = "Meet #Robot and #AI today"
    let original = TextDocument(
      rawText: source, textRevision: "r", indexUnit: .utf16, entities: [])
    for provider in [RoostDomain.Translation.xProvider, "cloud"] {
      let shown = RoostDomain.Translation(
        sourceRevision: "r", text: "这款产品#Robot借助传感器，#AI 与 #AIR 不同", detectedSource: "en",
        provider: provider
      ).rendered(original: original)
      let linked = shown.runs.filter { $0.link != nil }.map { String(shown[$0.range].characters) }
      #expect(linked.contains("#Robot"), "\(provider): \(linked)")
      #expect(linked.contains("#AI"), "\(provider): \(linked)")
      #expect(!linked.contains("#Robot借助传感器"))
    }
  }

  @Test func aTranslationKeptAsTextNamesLinksAsTheOriginalDoes() {
    let translation = RoostDomain.Translation(
      sourceRevision: "r", text: "试试 https://t.co/AAA111 吧\nhttps://t.co/BBB222",
      detectedSource: "en",
      provider: RoostDomain.Translation.stratoProvider)
    #expect(translation.preview(shownOriginal: "Try papero.dev/a now") == "试试 papero.dev/a 吧")
    #expect(translation.preview(shownOriginal: "Try it e.g. now") == "试试  吧")
    // Without such an address the translation is kept exactly.
    let plain = RoostDomain.Translation(
      sourceRevision: "r", text: "没有链接 ", detectedSource: "en",
      provider: RoostDomain.Translation.stratoProvider)
    #expect(plain.preview(shownOriginal: "No link") == "没有链接 ")
    let link = TextEntity(
      range: TextOffsets(4, 23), kind: .url, textRevision: "r", rawURL: "https://t.co/AAA111",
      expandedURL: "https://papero.dev/a", display: "papero.dev/a")
    let original = TextDocument(
      rawText: "Try https://t.co/AAA111", textRevision: "r", indexUnit: .utf16, entities: [link])
    let exported = PostImageTranslation(
      RoostDomain.Translation(
        sourceRevision: "r", text: "试试 https://t.co/AAA111", detectedSource: "en",
        provider: RoostDomain.Translation.stratoProvider), original: original)
    #expect(exported.text == "试试 papero.dev/a")
  }

  @Test func chineseTimesAndUnitsKeepASpaceAfterTheNumber() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let zh = ReadingDateFormat.narrowRelative(
      now.addingTimeInterval(-300), locale: Locale(identifier: "zh-Hans"))
    #expect(zh.format(now) == "5\u{A0}分钟前")
    let en = ReadingDateFormat.narrowRelative(
      now.addingTimeInterval(-300), locale: Locale(identifier: "en"))
    #expect(!en.format(now).contains("\u{A0}分"))
    #expect(HanNumberSpacing.spaced("1天") == "1\u{A0}天")
    #expect(HanNumberSpacing.spaced("昨天") == "昨天")
  }

  @Test func aTallPollPictureKeepsItsShapeWithoutBars() {
    let square = PollChoiceCard.imageSize(width: 320, aspect: 1)
    #expect(square == CGSize(width: 320, height: 260))
    let tall = PollChoiceCard.imageSize(width: 320, aspect: 0.5)
    #expect(tall == CGSize(width: 130, height: 260))
    let wide = PollChoiceCard.imageSize(width: 320, aspect: 2)
    #expect(wide == CGSize(width: 320, height: 160))
  }

  @Test func theHeaderMenuStartsWhereTheHeaderLineEnds() {
    // The menu's target, from the column's trailing edge outwards.
    let start = PostRowMetrics.headerMenuHitSize - PostRowMetrics.headerMenuOverhang
    #expect(start <= PostRowMetrics.headerMenuTrailingReservation(showsHeaderMenu: true))
    #expect(PostRowMetrics.headerMenuOverhang <= ReadingStyle.pageInset)
  }

  @Test func anotherReplyOrderKeepsThePlaceInTheFocusedPost() {
    let old = QueryIdentity(account: owner.id, timeline: .post, owner: "p", sort: "relevance")
    let new = QueryIdentity(account: owner.id, timeline: .post, owner: "p", sort: "likes")
    let block = TimelineListItemID.articleBlock(
      row: .focal(old, owner), articleID: "a", blockID: "3")
    #expect(
      block.underReplyOrder(from: old, to: new, account: owner)
        == .articleBlock(row: .focal(new, owner), articleID: "a", blockID: "3"))
    #expect(
      TimelineListItemID.detailEmptyReplies.underReplyOrder(from: old, to: new, account: owner)
        == nil)
  }

  @Test func aProfileAndLikesOpenAtTheirTop() {
    func opens(_ timeline: TimelineKind) -> Bool {
      TimelineInitialRestorePolicy.opensAtTop(
        QueryIdentity(account: owner.id, timeline: timeline))
    }
    #expect(opens(.user) && opens(.userName) && opens(.likes))
    #expect(!opens(.home) && !opens(.bookmarks) && !opens(.list) && !opens(.post))
  }

  /// A post of only a link or a picture still names itself in the browsing history.
  @Test func aPostWithoutWordsNamesItsLinkOrMedia() throws {
    let url = try #require(URL(string: "https://example.com/story"))
    let titled = PostCard(kind: .summary, url: url, title: "SYNTHETIC story", domain: "example.com")
    let plain = PostCard(kind: .summary, url: url, title: " ", domain: "example.com")
    #expect(TimelineExposureSnapshot.linkTitle(article: nil, card: titled) == "SYNTHETIC story")
    #expect(TimelineExposureSnapshot.linkTitle(article: nil, card: plain) == "example.com")
    #expect(TimelineExposureSnapshot.linkTitle(article: nil, card: nil) == nil)
    let article = ArticlePreview(id: "1", title: "SYNTHETIC article", preview: nil)
    #expect(
      TimelineExposureSnapshot.linkTitle(article: article, card: titled) == "SYNTHETIC article")

    func content(_ kinds: Set<ReadingHistoryKind>) -> ReadingHistoryContent {
      ReadingHistoryContent(text: "", authorName: nil, authorHandle: nil, kinds: kinds)
    }
    #expect(content([.photo]).wordlessTitle.key == "Photo")
    #expect(content([.photo, .video]).wordlessTitle.key == "Video")
    #expect(content([.text]).wordlessTitle.key == "Post without text")
    // A summary saved before titles were kept still opens.
    let old = Data(#"{"text":"","kinds":["photo"]}"#.utf8)
    #expect(try JSONDecoder().decode(ReadingHistoryContent.self, from: old).linkTitle == nil)
  }

  @Test func turningAPhotoTurnsItsSelection() {
    let selected = CGRect(x: 0.25, y: 0, width: 0.5, height: 0.125)
    let once = PhotoCropGeometry.turned(selected)
    #expect(once == CGRect(x: 0.875, y: 0.25, width: 0.125, height: 0.5))
    #expect(
      PhotoCropGeometry.turned(PhotoCropGeometry.turned(PhotoCropGeometry.turned(once)))
        == selected)
  }

  @MainActor @Test func aTrendWithoutFeedbackHasNoStatusLine() {
    let model = TrendFeedbackModel(source: nil, owner: owner)
    #expect(!model.showsStatus(ExploreTrend.Identity(name: "SYNTHETIC trend", target: nil)))
  }
}
