import SwiftUI

/// One text of an editor's form (a profile's name or bio, a list's name or description): its name
/// above in the caption step, the field, and its length under the field's trailing end while the
/// field has focus or the text nears or passes its limit. Past the limit the count turns red; the
/// reason the form cannot be saved is a failure `StatusRow` in the section's footer, in every
/// editor alike. At accessibility sizes the parts stay stacked, so nothing truncates.
struct EditorField<Input: View>: View {
  let title: LocalizedStringKey
  let count: Int
  let limit: Int
  /// Whether the field has focus, so its length shows while it is edited.
  var focused = false
  var countIdentifier: String? = nil
  @ViewBuilder let input: Input

  /// The length shows this many characters before the limit even without focus.
  static var nearLimit: Int { 10 }

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
      // The length shares the title's line, so its coming and going moves nothing below.
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.columnSpacing) {
        Text(title).foregroundStyle(.secondary).accessibilityHidden(true)
        Spacer(minLength: 0)
        if focused || count >= limit - Self.nearLimit {
          Text(verbatim: "\(count) / \(limit)").monospacedDigit()
            .foregroundStyle(count > limit ? Color.red : Color.secondary)
            .accessibilityLabel(Text("\(count) / \(limit) characters"))
            .accessibilityIdentifier(countIdentifier ?? "editor-field-count")
        }
      }
      .font(.caption)
      input
    }
    .padding(.vertical, ReadingStyle.lineGap)
  }
}

/// One text field of a form row, named above itself like an editor's: a prompt alone names the
/// field only until something is typed in it.
struct TitledField<Input: View>: View {
  let title: LocalizedStringKey
  @ViewBuilder let input: Input
  init(_ title: LocalizedStringKey, @ViewBuilder input: () -> Input) {
    self.title = title
    self.input = input()
  }
  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
      Text(title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
      input
    }
    .padding(.vertical, ReadingStyle.lineGap)
  }
}
