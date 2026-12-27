import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct NormalizerFixTests {
  private func post(_ id: String, text: String = "body", author: String = "author") -> JSONValue {
    .object([
      "__typename": .string("Tweet"), "rest_id": .string(id),
      "details": .object(["full_text": .string(text)]),
      "core": .object([
        "user_results": .object([
          "result": .object([
            "__typename": .string("User"), "rest_id": .string(author),
            "core": .object(["name": .string(author), "screen_name": .string(author)]),
          ])
        ])
      ]),
    ])
  }

  private func entry(_ id: String, post: JSONValue, sort: String = "90071992547409931234")
    -> JSONValue
  {
    .object([
      "entry_id": .string(id), "sort_index": .string(sort),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "content": .object([
          "__typename": .string("TimelineTweet"), "tweet_results": .object(["result": post]),
        ]),
      ]),
    ])
  }

  private func response(_ entries: [JSONValue]) -> JSONValue {
    .object([
      "data": .object([
        "timeline_response": .object([
          "timeline": .object([
            "instructions": .array([
              .object(["__typename": .string("TimelineAddEntries"), "entries": .array(entries)])
            ])
          ])
        ])
      ])
    ])
  }

  private func normalize(_ value: JSONValue, maximumDepth: Int = 6) async throws -> NormalizedBatch
  {
    let query = QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .home)
    let profile = try NormalizationProfile(
      name: "fixture-native", version: 1, timelinePath: ["data", "timeline_response", "timeline"],
      indexUnit: .utf16, maximumDepth: maximumDepth)
    return try await TimelineNormalizer.normalize(
      value, profile: profile,
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: "fixture-v1"))
  }

  @Test func aPostWithLimitedActionsStaysReadable() async throws {
    func wrapped(_ id: String, _ extra: [String: JSONValue]) -> JSONValue {
      var object = extra
      object["__typename"] = .string("TweetWithVisibilityResults")
      object["tweet"] = post(id)
      return .object(object)
    }
    let limits: JSONValue = .object([
      "limited_actions": .array(
        ["Reply", "Like", "SomethingNew"].map { .object(["action": .string($0)]) })
    ])
    let batch = try await normalize(
      response([
        entry("limited", post: wrapped("limited", ["limitedActionResults": limits])),
        // An interstitial beside the list still hides the post, as does a wrapper that says
        // nothing about why it is there.
        entry(
          "hidden",
          post: wrapped(
            "hidden", ["limitedActionResults": limits, "tweetInterstitial": .object([:])])),
        entry("bare", post: wrapped("bare", [:])),
        entry("plain", post: post("plain")),
      ]))
    let viewers = Dictionary(
      batch.entities.restrictiveUnion().postViewers.map { ($0.post.postID, $0) },
      uniquingKeysWith: { _, last in last })
    #expect(viewers["limited"]?.limitedActions == .value([.reply, .like]))
    #expect(viewers["plain"]?.limitedActions == .value([]))
    func visibility(_ id: String) -> FieldInput<PostVisibility>? {
      batch.entities.restrictiveUnion().postViewers.first {
        $0.post.postID == id && $0.visibility != .missing
      }?.visibility
    }
    #expect(visibility("limited") == .value(.visible))
    #expect(visibility("hidden") == .value(.limited(nil)))
    #expect(visibility("bare") == .value(.limited(nil)))
  }

  @Test(arguments: [false, true])
  func editHistoryTreatsHistoricalVersionAsFloorWithoutWeakeningStricterVisibility(
    latestFirst: Bool
  ) async throws {
    let profile = try NormalizationProfile(
      name: "edit-history", version: 1, timelinePath: ["timeline"], indexUnit: .utf16)
    let context = NormalizationContext(
      query: QueryIdentity(
        account: AccountID(userID: "reader"), timeline: .editHistory, owner: "v2"),
      direction: .refresh, responseRevision: "edit-rev")
    let editControl: JSONValue = .object([
      "edit_tweet_ids": .array([.string("v1"), .string("v2")])
    ])
    func versionPost(_ id: String, quote: JSONValue? = nil) throws -> JSONValue {
      var obj = try #require(post(id, text: "version \(id)", author: "author-1").objectValue)
      obj["edit_control"] = editControl
      if let quote { obj["quoted_status_result"] = .object(["result": quote]) }
      return .object(obj)
    }
    func module(_ entryID: String, sort: String, result: JSONValue) -> JSONValue {
      .object([
        "entryId": .string(entryID), "sortIndex": .string(sort),
        "content": .object([
          "__typename": .string("TimelineTimelineModule"),
          "items": .array([
            .object([
              "entryId": .string(entryID + "-item"),
              "item": .object([
                "itemContent": .object([
                  "__typename": .string("TimelineTweet"),
                  "tweet_results": .object(["result": result]),
                ])
              ]),
            ])
          ]),
        ]),
      ])
    }
    func historyPayload(nestedQuote: JSONValue?) throws -> JSONValue {
      let historical = module(
        "mod-hist", sort: "1",
        result: .object([
          "__typename": .string("TweetWithVisibilityResults"),
          "tweet": try versionPost("v1"),
        ]))
      let latest = module(
        "mod-latest", sort: "2", result: try versionPost("v2", quote: nestedQuote))
      let entries = latestFirst ? [latest, historical] : [historical, latest]
      return .object([
        "timeline": .object([
          "instructions": .array([
            .object(["__typename": .string("TimelineAddEntries"), "entries": .array(entries)])
          ])
        ])
      ])
    }

    // Plain historical version still upgrades from `.visible` to `.historicalVersion`.
    let plainPayload = try historyPayload(nestedQuote: nil)
    let plain = try await EditHistoryNormalizer.normalize(
      plainPayload, profile: profile, context: context)
    let plainV1 = plain.entities.postViewers.filter { $0.post == PostIdentity(postID: "v1") }
    #expect(!plainV1.isEmpty)
    #expect(plainV1.allSatisfy { $0.visibility == .value(.historicalVersion) })

    // Nested `TweetUnavailable` on v1 keeps `.unavailable` instead of downgrading to historical.
    let unavailablePayload = try historyPayload(
      nestedQuote: .object([
        "__typename": .string("TweetUnavailable"), "rest_id": .string("v1"),
        "message": .string("withheld"),
      ]))
    let unavailable = try await EditHistoryNormalizer.normalize(
      unavailablePayload, profile: profile, context: context)
    let unavailableV1 = unavailable.entities.postViewers.filter {
      $0.post == PostIdentity(postID: "v1")
    }
    #expect(!unavailableV1.isEmpty)
    #expect(unavailableV1.allSatisfy { $0.visibility == .value(.unavailable("withheld")) })

    // Nested limited wrapper on v1 keeps `.limited` instead of downgrading to historical.
    let limitedNestedV1 = try versionPost("v1")
    let limitedPayload = try historyPayload(
      nestedQuote: .object([
        "__typename": .string("TweetWithVisibilityResults"),
        "interstitial": .object(["text": .object(["text": .string("restricted")])]),
        "tweet": limitedNestedV1,
      ]))
    let limited = try await EditHistoryNormalizer.normalize(
      limitedPayload, profile: profile, context: context)
    let limitedV1 = limited.entities.postViewers.filter { $0.post == PostIdentity(postID: "v1") }
    #expect(!limitedV1.isEmpty)
    #expect(limitedV1.allSatisfy { $0.visibility == .value(.limited("restricted")) })
  }

  @Test func sparseAndPreviewTweetsPreserveExistingDisclosureWhileCompleteTweetsStillClear()
    async throws
  {
    let account = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let query = QueryIdentity(account: account.id, timeline: .home)
    let postID = PostIdentity(postID: "p-disc")
    let paidDisclosure = ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false)

    var paidJSON = try #require(post(postID.postID, text: "Sponsored post").objectValue)
    paidJSON["content_disclosure"] = .object([
      "advertising_disclosure": .object(["is_paid_promotion": .bool(true)])
    ])
    let sparseIDOnly: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string(postID.postID),
    ])
    let partialNoAuthor: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string(postID.postID),
      "details": .object(["full_text": .string("Partial without author")]),
    ])
    var preview = try #require(post(postID.postID, text: "Preview copy").objectValue)
    preview["__typename"] = .string("TweetPreviewDisplay")
    let sparseExplicitNull: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string(postID.postID),
      "content_disclosure": .null,
    ])
    let completeOmitted = post(postID.postID, text: "Cleared disclosure")

    #expect(ContentDisclosure.decodeTweet(sparseIDOnly) == .missing)
    #expect(ContentDisclosure.decodeTweet(partialNoAuthor) == .missing)
    #expect(ContentDisclosure.decodeTweet(.object(preview)) == .missing)
    #expect(ContentDisclosure.decodeTweet(sparseExplicitNull) == .null)
    #expect(ContentDisclosure.decodeTweet(completeOmitted) == .null)

    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    func commitPost(_ value: JSONValue, revision: String) async throws -> PostRecord? {
      let profile = try NormalizationProfile(
        name: "disc", version: 1, timelinePath: ["data", "timeline_response", "timeline"],
        indexUnit: .utf16)
      let batch = try await TimelineNormalizer.normalize(
        response([entry("e-1", post: value)]), profile: profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: revision))
      let ticket = try await store.begin(.refresh, binding: binding)
      let lease = RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation)
      try await store.commit(batch, ticket: ticket, lease: lease)
      return try await store.snapshot(binding).posts[postID]?.post
    }

    #expect(try await commitPost(.object(paidJSON), revision: "r1")?.disclosure == paidDisclosure)
    #expect(try await commitPost(sparseIDOnly, revision: "r2")?.disclosure == paidDisclosure)
    #expect(try await commitPost(partialNoAuthor, revision: "r3")?.disclosure == paidDisclosure)
    #expect(try await commitPost(.object(preview), revision: "r4")?.disclosure == paidDisclosure)
    #expect(try await commitPost(completeOmitted, revision: "r5")?.disclosure == nil)
    #expect(try await commitPost(.object(paidJSON), revision: "r6")?.disclosure == paidDisclosure)
    #expect(try await commitPost(sparseExplicitNull, revision: "r7")?.disclosure == nil)
  }

  @Test func createdPostDoesNotImpersonateFreshDetailReadForFocalOrQuotedPosts() async throws {
    let owner = AccountRef(id: AccountID(userID: "owner-1"), sessionGeneration: 1)
    let createdID = PostIdentity(postID: "created-1")
    let quotedID = PostIdentity(postID: "quoted-1")
    let mediaID = "media-video-1"

    func videoTweet(
      id: String, authorID: String, text: String, sensitive: Bool, allowDownload: Bool,
      quote: JSONValue? = nil
    ) -> JSONValue {
      var obj: [String: JSONValue] = [
        "__typename": .string("Tweet"), "rest_id": .string(id),
        "core": .object([
          "user_results": .object([
            "result": .object([
              "__typename": .string("User"), "rest_id": .string(authorID),
              "core": .object(["name": .string("Author"), "screen_name": .string("author")]),
            ])
          ])
        ]),
        "legacy": .object([
          "id_str": .string(id), "user_id_str": .string(authorID),
          "full_text": .string(text), "possibly_sensitive": .bool(sensitive),
          "extended_entities": .object([
            "media": .array([
              .object([
                "id_str": .string(mediaID), "type": .string("video"),
                "media_url_https": .string("https://pbs.twimg.com/thumb.jpg"),
                "allow_download_status": .object(["allow_download": .bool(allowDownload)]),
                "video_info": .object([
                  "variants": .array([
                    .object([
                      "url": .string("https://video.twimg.com/clip.mp4"),
                      "content_type": .string("video/mp4"), "bit_rate": .integer(800_000),
                    ])
                  ])
                ]),
              ])
            ])
          ]),
        ]),
      ]
      if let quote { obj["quoted_status_result"] = .object(["result": quote]) }
      return .object(obj)
    }

    let quotedInCreate = videoTweet(
      id: quotedID.postID, authorID: "other-author", text: "Quoted video",
      sensitive: false, allowDownload: true)
    let createdResponse: JSONValue = .object([
      "create_tweet": .object([
        "tweet_results": .object([
          "result": videoTweet(
            id: createdID.postID, authorID: owner.id.userID, text: "My quote post",
            sensitive: false, allowDownload: true, quote: quotedInCreate)
        ])
      ])
    ])

    let createdResult = try TimelineNormalizer.createdPost(
      createdResponse, post: createdID, owner: owner)
    let createdDelta = try #require(createdResult)
    let focalPatch = try #require(createdDelta.posts.first { $0.id == createdID })
    let quotedPatch = try #require(createdDelta.posts.first { $0.id == quotedID })
    // CreateTweet omits optional detail fields and must not claim a fresh focal detail read.
    #expect(focalPatch.articlePreview == .missing)
    #expect(focalPatch.communityNote == .missing)
    #expect(focalPatch.sensitiveReadComplete != true)
    #expect(quotedPatch.sensitiveReadComplete != true)
    if case .value(let quotedMedia) = quotedPatch.media {
      #expect(quotedMedia.first?.downloadPermissionIsComplete == false)
    } else {
      Issue.record("Expected quoted media in createdPost delta")
    }

    // End-to-end store merge: seeding the created post cannot weaken cached restrictions on Q.
    let store = TimelineStore()
    let homeQuery = QueryIdentity(account: owner.id, timeline: .home)
    let homeBinding = try await store.bind(slotID: UUID(), query: homeQuery, account: owner)
    let seedProfile = try NormalizationProfile(
      name: "home", version: 1, timelinePath: ["data", "timeline_response", "timeline"],
      indexUnit: .utf16)
    let seedBatch = try await TimelineNormalizer.normalize(
      response([
        entry(
          "e-q",
          post: videoTweet(
            id: quotedID.postID, authorID: "other-author", text: "Quoted video",
            sensitive: true, allowDownload: false))
      ]),
      profile: seedProfile,
      context: NormalizationContext(query: homeQuery, direction: .refresh, responseRevision: "s1"))
    let ticket = try await store.begin(.refresh, binding: homeBinding)
    let lease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(seedBatch, ticket: ticket, lease: lease)
    try await store.seedCreatedPost(createdID, entities: createdDelta, owner: owner)

    let storedQuotedProjection = try await store.effectiveRestrictions(
      appearance: PostAppearance(post: quotedID), owner: owner
    ).content
    let storedQuoted = try #require(storedQuotedProjection?.post)
    #expect(storedQuoted.possiblySensitive == true)
    #expect(storedQuoted.media?.first?.allowDownload == false)

    // Contrast: a real `.post` `.refresh` detail read marks ONLY the focal post complete,
    // never a nested quoted post.
    let detailQuery = QueryIdentity(account: owner.id, timeline: .post, owner: createdID.postID)
    let detailBatch = try await TimelineNormalizer.normalize(
      response([
        entry(
          "e-detail",
          post: videoTweet(
            id: createdID.postID, authorID: owner.id.userID, text: "My quote post",
            sensitive: false, allowDownload: true, quote: quotedInCreate))
      ]),
      profile: seedProfile,
      context: NormalizationContext(
        query: detailQuery, direction: .refresh, responseRevision: "d1"))
    let detailFocal = try #require(detailBatch.entities.posts.first { $0.id == createdID })
    let detailQuoted = try #require(detailBatch.entities.posts.first { $0.id == quotedID })
    #expect(detailFocal.sensitiveReadComplete == true)
    #expect(detailFocal.articlePreview == .null)
    #expect(detailFocal.communityNote == .null)
    if case .value(let focalMedia) = detailFocal.media {
      #expect(focalMedia.first?.downloadPermissionIsComplete == true)
    } else {
      Issue.record("Expected focal media in detail batch")
    }
    #expect(detailQuoted.sensitiveReadComplete != true)
    if case .value(let detailQuotedMedia) = detailQuoted.media {
      #expect(detailQuotedMedia.first?.downloadPermissionIsComplete == false)
    } else {
      Issue.record("Expected quoted media in detail batch")
    }
  }

  @Test func promotedContentFiltersEntryIdAndTypeSnakeCaseAliasesConsistently() async throws {
    let camelPromoted: JSONValue = .object([
      "entryId": .string("promoted-tweet-1"), "sortIndex": .string("10"),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "itemContent": .object([
          "__typename": .string("TimelineTweet"),
          "tweet_results": .object(["result": post("ad-camel")]),
        ]),
      ]),
    ])
    let snakePromoted: JSONValue = .object([
      "entry_id": .string("promoted-tweet-1"), "sort_index": .string("10"),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "content": .object([
          "__typename": .string("TimelineTweet"),
          "tweet_results": .object(["result": post("ad-snake")]),
        ]),
      ]),
    ])
    let typePromoted: JSONValue = .object([
      "entry_id": .string("tweet-type"), "sort_index": .string("9"),
      "content": .object([
        "type": .string("TimelineTimelineItem"),
        "content": .object([
          "type": .string("PromotedTweet"),
          "tweet_results": .object(["result": post("ad-type")]),
        ]),
      ]),
    ])
    let snakeItemTypePromoted: JSONValue = .object([
      "entry_id": .string("tweet-item-type"), "sort_index": .string("8"),
      "content": .object([
        "entry_type": .string("TimelineTimelineItem"),
        "content": .object([
          "item_type": .string("PromotedTweet"),
          "tweet_results": .object(["result": post("ad-item-type")]),
        ]),
      ]),
    ])
    let injectionPromoted: JSONValue = .object([
      "entry_id": .string("tweet-inj"), "sort_index": .string("7"),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "clientEventInfo": .object(["injection_type": .string("Promoted")]),
        "content": .object([
          "__typename": .string("TimelineTweet"),
          "tweet_results": .object(["result": post("ad-inj")]),
        ]),
      ]),
    ])
    let moduleWithPromotedSibling: JSONValue = .object([
      "entry_id": .string("mod-mixed"), "sort_index": .string("6"),
      "content": .object([
        "__typename": .string("TimelineTimelineModule"),
        "items": .array([
          .object([
            "entry_id": .string("promoted-child-1"),
            "item": .object([
              "itemContent": .object([
                "__typename": .string("TimelineTweet"),
                "tweet_results": .object(["result": post("ad-child")]),
              ])
            ]),
          ]),
          .object([
            "entry_id": .string("organic-child-1"),
            "item": .object([
              "itemContent": .object([
                "__typename": .string("TimelineTweet"),
                "tweet_results": .object(["result": post("organic-child")]),
              ])
            ]),
          ]),
        ]),
      ]),
    ])
    let organicMentioningPromoted = entry(
      "tweet-organic", post: post("organic-text", text: "I was promoted at work today"), sort: "5")
    let opaqueFrame: JSONValue = .object([
      "entry_id": .string("frame-1"), "sort_index": .string("4"),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "content": .object([
          "__typename": .string("TimelineFrame"),
          "payload": .string(#"{"entry_id":"promoted-opaque"}"#),
        ]),
      ]),
    ])

    let batch = try await normalize(
      response([
        camelPromoted, snakePromoted, typePromoted, snakeItemTypePromoted, injectionPromoted,
        moduleWithPromotedSibling, organicMentioningPromoted, opaqueFrame,
      ]))
    guard case .add(let entries) = batch.patch.instructions.first else {
      Issue.record("Missing entries")
      return
    }
    #expect(entries.map(\.id.entryID) == ["mod-mixed", "tweet-organic", "frame-1"])
    #expect(Set(batch.entities.posts.map(\.id.postID)) == ["organic-child", "organic-text"])
    if case .module(let children) = entries.first?.content {
      #expect(children.map(\.id) == ["organic-child-1"])
    } else {
      Issue.record("Expected module with surviving organic sibling")
    }
  }

  @Test func threadPostDetailRejectsWrappedTombstonesAndAcceptsTypelessWrappedQuotes() throws {
    let focalID = PostIdentity(postID: "focal-1")
    let quotedID = PostIdentity(postID: "quoted-1")
    func wrapConversation(_ result: JSONValue) -> JSONValue {
      .object([
        "timeline": .object([
          "instructions": .array([
            .object([
              "__typename": .string("TimelineAddEntries"),
              "entries": .array([
                .object([
                  "entryId": .string("tweet-\(focalID.postID)"),
                  "content": .object([
                    "itemContent": .object(["tweet_results": .object(["result": result])])
                  ]),
                ])
              ]),
            ])
          ])
        ])
      ])
    }
    func focalBody(typename: String? = "Tweet", quoteResult: JSONValue? = nil) -> JSONValue {
      var legacy: [String: JSONValue] = [
        "id_str": .string(focalID.postID), "user_id_str": .string("author-1"),
        "conversation_id_str": .string(focalID.postID), "full_text": .string("Focal text"),
        "is_quote_status": .bool(quoteResult != nil),
      ]
      if quoteResult != nil { legacy["quoted_status_id_str"] = .string(quotedID.postID) }
      var body: [String: JSONValue] = [
        "rest_id": .string(focalID.postID),
        "core": .object([
          "user_results": .object([
            "result": .object(["rest_id": .string("author-1")])
          ])
        ]),
        "legacy": .object(legacy),
      ]
      if let typename { body["__typename"] = .string(typename) }
      if let quoteResult { body["quoted_status_result"] = .object(["result": quoteResult]) }
      return .object(body)
    }

    // Wrapped focal tombstone must be rejected even if it carries synthetic tweet fields.
    let wrappedTombstone = wrapConversation(
      .object([
        "__typename": .string("TweetWithVisibilityResults"),
        "tweet": focalBody(typename: "TweetTombstone"),
      ]))
    #expect(throws: ThreadDetailError.unconfirmed) {
      _ = try ThreadPostDetail.decode(wrappedTombstone, timelinePath: ["timeline"], post: focalID)
    }

    // Wrapped focal tweet that omits inner `__typename` remains accepted with management closed.
    let wrappedTypeless = wrapConversation(
      .object([
        "__typename": .string("TweetWithVisibilityResults"),
        "tweet": focalBody(typename: nil),
      ]))
    let decodedWrapped = try ThreadPostDetail.decode(
      wrappedTypeless, timelinePath: ["timeline"], post: focalID)
    #expect(decodedWrapped.post == focalID && !decodedWrapped.managementAvailable)

    // Focal tweet quoting a visibility-wrapped tweet that omits inner `__typename` confirms quote.
    let typelessQuoted = wrapConversation(
      focalBody(
        quoteResult: .object([
          "__typename": .string("TweetWithVisibilityResults"),
          "tweet": .object([
            "rest_id": .string(quotedID.postID),
            "legacy": .object(["id_str": .string(quotedID.postID)]),
          ]),
        ])))
    let withQuote = try ThreadPostDetail.decode(
      typelessQuoted, timelinePath: ["timeline"], post: focalID)
    #expect(withQuote.quoteEvidence == .value(quotedID))

    // Focal tweet quoting a visibility-wrapped tombstone does not confirm quote evidence.
    let tombstoneQuoted = wrapConversation(
      focalBody(
        quoteResult: .object([
          "__typename": .string("TweetWithVisibilityResults"),
          "tweet": .object([
            "__typename": .string("TweetTombstone"), "rest_id": .string(quotedID.postID),
          ]),
        ])))
    let withTombstoneQuote = try ThreadPostDetail.decode(
      tombstoneQuoted, timelinePath: ["timeline"], post: focalID)
    #expect(withTombstoneQuote.quoteEvidence == .missing)
  }

  @Test func typeaheadDeduplicatesUsersWithUnknownEligibilityInFirstSeenOrder() throws {
    var rows: [JSONValue] = [
      // First appearance has no screen_name and no can_media_tag (`nil`).
      .object(["id_str": .string("u1")]),
      .object(["id_str": .string("u2"), "screen_name": .string("second"), "name": .string("Two")]),
      // Repeated nil eligibility must not duplicate u2 in output order.
      .object(["id_str": .string("u2"), "screen_name": .string("second")]),
      // u1 later provides display info and true, then false (refusal wins).
      .object([
        "id_str": .string("u1"), "screen_name": .string("first"), "name": .string("One"),
        "can_media_tag": .bool(true),
      ]),
      .object(["id_str": .string("u1"), "can_media_tag": .bool(false)]),
    ]
    for index in 3...500 {
      rows.append(
        .object([
          "id_str": .string("u\(index)"), "screen_name": .string("user_\(index)"),
        ]))
    }
    let decoded = try TypeaheadNormalizer.decode(
      .object(["users": .array(rows)]), context: .photoTagging, query: "u")
    #expect(decoded.users.count == 500)
    #expect(decoded.users[0].id == UserIdentity(userID: "u1"))
    #expect(decoded.users[0].username == "first")
    #expect(decoded.users[0].mediaTagging == false)
    #expect(decoded.users[1].id == UserIdentity(userID: "u2"))
    #expect(decoded.users[1].username == "second")
    #expect(decoded.users[1].mediaTagging == nil)
    #expect(decoded.users.last?.id == UserIdentity(userID: "u500"))
  }
}
