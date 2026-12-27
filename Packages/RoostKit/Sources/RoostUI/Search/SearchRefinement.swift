public import Foundation
import RoostDomain
import Synchronization

/// The advanced form accepts literal values. The ordinary search box does not use this builder.
public nonisolated struct SearchRefinement: Sendable, Equatable {
  public enum Validation: Error, Equatable {
    case invalidAuthor, invalidDates, empty
    case invalidLiteral, invalidHashtag, invalidLanguage, invalidNumber
  }
  public var term: String
  public var exactPhrase = ""
  public var anyWords = ""
  public var excludedWords = ""
  public var hashtags = ""
  public var languageCode = ""
  public var author = ""
  public var recipient = ""
  public var mentioning = ""
  public var repliesOnly = false
  public var linksOnly = false
  public var minimumReplies = ""
  public var minimumLikes = ""
  public var minimumReposts = ""
  public var peopleYouFollow = false
  public var sinceInput = ""
  public var untilInput = ""
  public var since: Date? {
    get { try? Self.day(sinceInput) }
    set { sinceInput = newValue.map(Self.dayString) ?? "" }
  }
  public var until: Date? {
    get { try? Self.day(untilInput) }
    set { untilInput = newValue.map(Self.dayString) ?? "" }
  }
  public init(term: String = "") { self.term = term }

  /// The form for what is already in the search box. What each field would write goes back to
  /// that field (a quoted phrase, a hashtag, `from:`, `min_faves:`, a date…), so opening the form
  /// and searching again leaves the query as it was. Text with a part the form has no field for
  /// stays whole among the words.
  public init(typed: String) {
    self.init(term: typed)
    var draft = SearchRefinement()
    var words: [String] = []
    guard let tokens = Self.tokens(typed) else { return }
    for token in tokens {
      if !draft.take(token) {
        guard !token.contains(where: { "\"():".contains($0) }),
          !["OR", "AND"].contains(token.uppercased())
        else { return }
        words.append(token)
      }
    }
    draft.term = words.joined(separator: " ")
    self = draft
  }

  /// The words, quoted phrases and parenthesised groups, in order; nil when a quote or a
  /// parenthesis is not closed or touches a word.
  private static func tokens(_ text: String) -> [String]? {
    var tokens: [String] = []
    var rest = text[...]
    while let start = rest.firstIndex(where: { !$0.isWhitespace }) {
      rest = rest[start...]
      let closing: Character? = rest.first == "\"" ? "\"" : rest.first == "(" ? ")" : nil
      let end: Substring.Index
      if let closing {
        guard let close = rest.dropFirst().firstIndex(of: closing) else { return nil }
        end = rest.index(after: close)
        guard end == rest.endIndex || rest[end].isWhitespace else { return nil }
      } else {
        end = rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
      }
      tokens.append(String(rest[..<end]))
      rest = rest[end...]
    }
    return tokens
  }

  /// Moves one token into its field; false when no free field writes it.
  private mutating func take(_ token: String) -> Bool {
    func fill(_ path: WritableKeyPath<SearchRefinement, String>, _ value: String) -> Bool {
      guard !value.isEmpty, self[keyPath: path].isEmpty else { return false }
      self[keyPath: path] = value
      return true
    }
    if token.hasPrefix("\""), token.hasSuffix("\""), token.count > 2 {
      return fill(
        \.exactPhrase, token.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines))
    }
    var values = [token]
    if token.hasPrefix("("), token.hasSuffix(")") {
      values = token.dropFirst().dropLast().components(separatedBy: " OR ")
        .map { $0.trimmingCharacters(in: .whitespaces) }
      guard values.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) }) else {
        return false
      }
    }
    func all(_ prefix: String, _ path: WritableKeyPath<SearchRefinement, String>, account: Bool)
      -> Bool?
    {
      guard values.allSatisfy({ $0.lowercased().hasPrefix(prefix) }) else { return nil }
      let names = values.map { String($0.dropFirst(prefix.count)) }
      guard
        names.allSatisfy({
          account
            ? SearchAuthor.username($0) != nil
            : $0.range(of: #"^[\p{L}\p{M}\p{N}_]+$"#, options: .regularExpression) != nil
        })
      else { return false }
      return fill(path, names.joined(separator: " "))
    }
    if let taken = all("from:", \.author, account: true) ?? all("to:", \.recipient, account: true)
      ?? all("@", \.mentioning, account: true) ?? all("#", \.hashtags, account: false)
    {
      return taken
    }
    if token.hasPrefix("(") {
      guard !values.contains(where: { $0.contains(where: { "\"():#@$-".contains($0) }) }) else {
        return false
      }
      return fill(\.anyWords, values.joined(separator: " "))
    }
    if token.count > 1, token.hasPrefix("-"), !token.contains(where: { "\"():".contains($0) }) {
      excludedWords += (excludedWords.isEmpty ? "" : " ") + token.dropFirst()
      return true
    }
    let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { return false }
    let digits = parts[1].utf8.allSatisfy { (48...57).contains($0) }
    switch parts[0].lowercased() {
    case "min_replies" where digits: return fill(\.minimumReplies, parts[1])
    case "min_faves" where digits: return fill(\.minimumLikes, parts[1])
    case "min_retweets" where digits: return fill(\.minimumReposts, parts[1])
    case "since": return (try? Self.day(parts[1])) != nil && fill(\.sinceInput, parts[1])
    case "until": return (try? Self.day(parts[1])) != nil && fill(\.untilInput, parts[1])
    case "filter":
      switch parts[1].lowercased() {
      case "links": linksOnly = true
      case "replies": repliesOnly = true
      case "follows": peopleYouFollow = true
      default: return false
      }
      return true
    default: return false
    }
  }

  /// The free-text fields, so a refusal can say which one it is about.
  public enum Field: CaseIterable, Sendable {
    case term, exactPhrase, anyWords, excludedWords, hashtags
    case author, recipient, mentioning, minimumReplies, minimumLikes, minimumReposts

    var path: WritableKeyPath<SearchRefinement, String> {
      switch self {
      case .term: \.term
      case .exactPhrase: \.exactPhrase
      case .anyWords: \.anyWords
      case .excludedWords: \.excludedWords
      case .hashtags: \.hashtags
      case .author: \.author
      case .recipient: \.recipient
      case .mentioning: \.mentioning
      case .minimumReplies: \.minimumReplies
      case .minimumLikes: \.minimumLikes
      case .minimumReposts: \.minimumReposts
      }
    }
  }
  /// The first field that fails with `failure` on its own.
  public func field(of failure: Validation) -> Field? {
    guard failure != .empty else { return nil }
    return Field.allCases.first { field in
      var alone = SearchRefinement()
      alone[keyPath: field.path] = self[keyPath: field.path]
      do {
        _ = try alone.query()
        return false
      } catch { return (error as? Validation) == failure }
    }
  }

  public func query(availableLanguages: Set<String> = []) throws -> String {
    let inputs = [
      term, exactPhrase, anyWords, excludedWords, hashtags, author, recipient, mentioning,
      languageCode, minimumReplies, minimumLikes, minimumReposts, sinceInput, untilInput,
    ]
    guard inputs.allSatisfy({ $0.utf8.count <= 4096 }) else { throw Validation.invalidLiteral }
    func words(_ value: String) -> [String] {
      value.split(whereSeparator: \.isWhitespace).map(String.init)
    }
    func literal(_ word: String) throws -> String {
      guard !word.contains("\""), !word.contains("\\"),
        !word.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { throw Validation.invalidLiteral }
      let syntax =
        word.contains(where: { "():".contains($0) })
        || word.first.map({ "-#@$".contains($0) }) == true
        || ["OR", "AND"].contains(word.uppercased())
      return syntax ? "\"" + word + "\"" : word
    }
    func group(_ values: [String]) -> String? {
      // One value needs no parentheses, so a search typed without them is not rewritten.
      values.count > 1 ? "(" + values.joined(separator: " OR ") + ")" : values.first
    }
    func accounts(_ text: String, prefix: String) throws -> String? {
      let values = try words(text).map { token in
        // A leading @ is how people write a username; it is dropped as # is for hashtags. The
        // profile's author search checks its username the same way (`SearchAuthor`).
        guard let value = SearchAuthor.username(token) else { throw Validation.invalidAuthor }
        return prefix + value
      }
      return group(values)
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let since = try Self.day(sinceInput)
    let until = try Self.day(untilInput)
    for date in [since, until].compactMap({ $0 }) {
      guard date.timeIntervalSince1970.isFinite,
        (1...9999).contains(calendar.component(.year, from: date))
      else { throw Validation.invalidDates }
    }
    if let since, let until, calendar.startOfDay(for: since) >= calendar.startOfDay(for: until) {
      throw Validation.invalidDates
    }
    var parts: [String] = []
    parts += try words(term).map(literal)
    let exact = exactPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !exact.contains(where: { $0.isWhitespace && $0 != " " }) else {
      throw Validation.invalidLiteral
    }
    for word in words(exact) { _ = try literal(word) }
    if !exact.isEmpty { parts.append("\"" + exact + "\"") }
    if let any = group(try words(anyWords).map(literal)) { parts.append(any) }
    parts += try words(excludedWords).map { "-" + (try literal($0)) }
    let tags = try words(hashtags).map { token in
      let value = token.hasPrefix("#") ? String(token.dropFirst()) : token
      guard value.range(of: #"^[\p{L}\p{M}\p{N}_]+$"#, options: .regularExpression) != nil else {
        throw Validation.invalidHashtag
      }
      return "#" + value
    }
    if let tags = group(tags) { parts.append(tags) }
    let language = languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
    if !language.isEmpty {
      guard availableLanguages.contains(language),
        language.range(of: #"^[a-z]{2,3}(?:-[a-z0-9]{1,8}){0,2}$"#, options: .regularExpression)
          != nil
      else { throw Validation.invalidLanguage }
      parts.append("lang:" + language)
    }
    if let value = try accounts(author, prefix: "from:") { parts.append(value) }
    if let value = try accounts(recipient, prefix: "to:") { parts.append(value) }
    if let value = try accounts(mentioning, prefix: "@") { parts.append(value) }
    for (text, name) in [
      (minimumReplies, "min_replies"), (minimumLikes, "min_faves"),
      (minimumReposts, "min_retweets"),
    ] {
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !value.isEmpty {
        guard value.utf8.count <= 20, value.utf8.allSatisfy({ (48...57).contains($0) }),
          let count = Int64(value), count >= 0
        else { throw Validation.invalidNumber }
        parts.append(name + ":" + String(count))
      }
    }
    if let until { parts.append("until:" + Self.dayFormatter.withLock { $0.string(from: until) }) }
    if let since { parts.append("since:" + Self.dayFormatter.withLock { $0.string(from: since) }) }
    if linksOnly { parts.append("filter:links") }
    if repliesOnly { parts.append("filter:replies") }
    if peopleYouFollow { parts.append("filter:follows") }
    guard !parts.isEmpty else { throw Validation.empty }
    return parts.joined(separator: " ")
  }
  /// One formatter for every field and query; making one per read showed on each keystroke.
  private static let dayFormatter: Mutex<DateFormatter> = {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.isLenient = false
    return Mutex(formatter)
  }()
  private static func day(_ input: String) throws -> Date? {
    guard !input.isEmpty else { return nil }
    guard input.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
      !input.hasPrefix("0000"),
      let value = dayFormatter.withLock({ $0.date(from: input) }),
      dayFormatter.withLock({ $0.string(from: value) }) == input
    else { throw Validation.invalidDates }
    return value
  }
  private static func dayString(_ value: Date) -> String {
    guard value.timeIntervalSince1970.isFinite,
      (-62_135_596_800...253_402_300_799).contains(value.timeIntervalSince1970)
    else { return "invalid-date" }
    let text = dayFormatter.withLock { $0.string(from: value) }
    return text.utf8.count == 10 ? text : "invalid-date"
  }
}
