import Foundation

nonisolated extension AttributedString {
  /// The text for a preview of a few lines: no blank space around it, and one paragraph with
  /// line breaks, since text cut at the end of a paragraph gets no ellipsis and would read as
  /// if it ended there. `joiningBlankLines` also leaves out the empty lines inside it, which
  /// would take the few lines there are.
  func excerpt(joiningBlankLines: Bool = false) -> AttributedString {
    var result = AttributedString()
    // Breaks and spaces wait here until a visible character follows them.
    var waiting: [(text: String, attributes: AttributeContainer)] = []
    var broke = false
    for run in runs {
      var piece = ""
      for character in self[run.range].characters {
        if character.isNewline {
          if result.characters.isEmpty, piece.isEmpty { continue }
          if !(joiningBlankLines && broke) {
            waiting.append(("\u{2028}", run.attributes))
          }
          broke = true
        } else if character.isWhitespace {
          if result.characters.isEmpty, piece.isEmpty { continue }
          waiting.append((String(character), run.attributes))
        } else {
          if !waiting.isEmpty {
            result.append(AttributedString(piece, attributes: run.attributes))
            piece = ""
            for item in waiting {
              result.append(AttributedString(item.text, attributes: item.attributes))
            }
            waiting = []
          }
          broke = false
          piece.append(character)
        }
      }
      result.append(AttributedString(piece, attributes: run.attributes))
    }
    return result
  }
}
