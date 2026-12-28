import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import SwiftUI

struct PostingLimitNotice: View {
  var body: some View {
    StatusRow(
      tone: .unknown,
      Text("X is temporarily limiting posts. Your draft is saved. Wait for the limit to reset.")
    )
    .accessibilityIdentifier("composer-post-limited")
  }
}

/// A process-owned operation; only observation belongs to this view. Each state reads as a
/// status row with its symbol (work under way with a spinner), in the footnote size, so a
/// publication looks the same in the editor, in Drafts and for each part of a thread.
struct PublishProgressView: View {
  let snapshot: PublishTaskSnapshot
  /// When the draft was last saved, in a list of drafts: the status line ends with it, as a row's
  /// details end with their time.
  var date: Date? = nil
  let cancel: () -> Void
  @Environment(\.locale) private var locale
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var timeZone

  /// The status, then " · 5m" when the row has a time.
  private func dated(_ message: Text) -> Text {
    guard let date else { return message }
    let time = ReadingDate.text(date, locale: locale, calendar: calendar, timeZone: timeZone)
    return Text("\(message)\(DatedText.separator)\(time)")
  }
  private func status(_ tone: NoticeTone, _ message: Text) -> StatusRow {
    StatusRow(tone: tone, dated(message))
  }
  private func working(_ message: Text) -> StatusRow {
    StatusRow(working: dated(message))
  }

  static func codeSummary(_ codes: [Int]) -> String? {
    let text = codes.map(String.init).joined(separator: ", ")
    return codes.isEmpty ? nil : String(localized: "Refusal codes: \(text)")
  }

  private var verificationTitle: LocalizedStringKey {
    snapshot.requiresCommunityConfirmation ? "Checking community post…" : "Checking posted media…"
  }
  private var verificationMessage: LocalizedStringKey {
    snapshot.requiresCommunityConfirmation
      ? "The community post still needs a fresh check. Your draft is kept."
      : "Posted media still need a fresh check. Your draft is kept."
  }
  var body: some View {
    StoppableStatus {
      if snapshot.stopping {
        working(Text("Stopping…"))
      } else {
        switch snapshot.phase {
        case .preparing: working(Text("Preparing post…"))
        case .uploading:
          AttachmentUploadProgressView(
            progress: snapshot.upload,
            index: min(snapshot.totalAttachments, snapshot.completedAttachments + 1),
            total: snapshot.totalAttachments)
        case .metadata: working(Text("Saving photo descriptions…"))
        case .publishing:
          working(Text("Waiting for X to confirm the post…"))
        case .verifying: working(Text(verificationTitle))
        case .needsVerification: status(.unknown, Text(verificationMessage))
        case .completed: status(.success, Text("Post confirmed"))
        case .confirmedEarlier:
          status(.success, Text("Earlier post confirmed; edited draft kept."))
        case .cancelled:
          dated(Text("Posting stopped. Your draft is kept.")).foregroundStyle(.secondary)
        case .interrupted:
          status(.failure, Text("Upload interrupted. Your draft is kept."))
        case .failed(.publishing) where !snapshot.refusalCodes.isEmpty:
          // X answered and refused: this is a refusal, not an uncertain attempt.
          if snapshot.failureCause == .rateLimited {
            PostingLimitNotice()
          } else {
            status(.failure, Text("X refused this post. Your draft is kept."))
          }
          if let codes = Self.codeSummary(snapshot.refusalCodes) {
            Text(codes).foregroundStyle(.secondary)
              .accessibilityIdentifier("composer-refusal-codes")
          }
        case .failed(let stage)
        where snapshot.refusalCodes.isEmpty && !snapshot.dispatched
          && stage != .publishing && stage != .verifying:
          // Nothing was handed to the transport, so the draft is simply unsent.
          status(.failure, Text("Posting failed before anything was sent. Your draft is kept."))
        case .failed(.publishing) where !snapshot.dispatched:
          status(.failure, Text("Posting failed before anything was sent. Your draft is kept."))
        case .failed(.publishing):
          // The request left the device, so it may have been accepted even without an answer.
          if snapshot.failureCause == .rateLimited {
            status(
              .unknown,
              Text(
                "X is limiting posts and didn't confirm this one. Check your profile before posting it again."
              ))
          } else {
            status(.unknown, Text("This post may already be on X. Check your profile."))
          }
        case .failed: status(.failure, Text("Posting failed. Your draft is kept."))
        }
      }
    } stop: {
      if snapshot.canCancel {
        Button("Stop before posting", role: .destructive, action: cancel)
          .buttonStyle(.borderless).overhangingTarget()
          .accessibilityIdentifier("composer-stop-upload")
      }
    }
    .font(.footnote)
    .accessibilityIdentifier("publication-progress")
  }
}

/// A publication's status with its Stop at the end of the same row, so the text under it stays
/// put when stopping is no longer possible. Under the status at accessibility sizes.
private struct StoppableStatus<Status: View, Stop: View>: View {
  @ViewBuilder let status: Status
  @ViewBuilder let stop: Stop
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    let layout =
      dynamicType.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingStyle.componentSpacing))
      : AnyLayout(
        HStackLayout(alignment: .firstTextBaseline, spacing: ReadingStyle.columnSpacing))
    layout {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) { status }
        .frame(maxWidth: .infinity, alignment: .leading)
      stop.fixedSize()
    }
  }
}

/// The same stage presentation is used for ordinary posts and each part of a thread.
struct AttachmentUploadProgressView: View {
  let progress: UploadProgress?
  let index: Int
  let total: Int
  var body: some View {
    // Every stage is one row of the same height, its progress in the words: a bar that comes
    // and goes moved the text being read.
    Group {
      switch progress?.stage {
      case .processing:
        StatusRow(
          working: amount(
            Text("Processing attachment \(index) of \(total)…"),
            progress?.processingPercent.map { Double($0) / 100 }))
      case .finalizing:
        StatusRow(working: Text("Confirming attachment \(index) of \(total)…"))
      case .appending:
        StatusRow(
          working: amount(
            Text("Uploading attachment \(index) of \(total)…"),
            progress.map { Double($0.transferredBytes) / Double(max(1, $0.totalBytes)) }))
      default:
        StatusRow(working: Text("Preparing attachment \(index) of \(total)…"))
      }
    }.accessibilityIdentifier("attachment-upload-progress")
  }
  private func amount(_ message: Text, _ fraction: Double?) -> Text {
    guard let fraction else { return message }
    let percent = Text(min(1, max(0, fraction)), format: .percent.precision(.fractionLength(0)))
      .monospacedDigit()
    return Text("\(message)\(DatedText.separator)\(percent)")
  }
}

/// Uses the same persisted prefix and coordinator phase as the thread editor; it never
/// starts or retries work when the drafts list opens.
struct ThreadPublicationSummary: View {
  let snapshot: ThreadPublishSnapshot
  var stopIdentifier = "draft-thread-stop"
  let stop: () -> Void
  var body: some View {
    StoppableStatus {
      if snapshot.stopping {
        StatusRow(working: Text("Stopping…"))
      } else {
        switch snapshot.phase {
        case .idle: EmptyView()
        case .preparing(.uploading):
          AttachmentUploadProgressView(
            progress: snapshot.upload,
            index: min(
              snapshot.group.nextItem?.allAttachments.count ?? 0,
              (snapshot.group.nextItem?.allAttachments.filter { $0.upload != nil }.count ?? 0) + 1),
            total: snapshot.group.nextItem?.allAttachments.count ?? 0)
        case .preparing(.publishing): StatusRow(working: Text("Waiting for X to confirm the post…"))
        case .preparing: StatusRow(working: Text("Publishing the next part…"))
        case .verifying: StatusRow(working: Text("Confirming the author and reply chain…"))
        case .stopped:
          StatusRow(
            tone: .unknown,
            Text("Thread stopped. Confirmed posts are kept; unsent parts remain drafts."))
        case .completed: StatusRow(tone: .success, Text("Thread posted."))
        case .failed(.publishing) where snapshot.failureCause == .rateLimited:
          PostingLimitNotice()
        case .failed:
          StatusRow(
            tone: .failure,
            Text(
              "The next part could not be prepared. Edit it and continue from the saved prefix."))
        case .needsVerification:
          StatusRow(
            tone: .unknown,
            Text("This post was acknowledged. A fresh detail check is required before continuing.")
          )
        case .uncertain:
          if snapshot.failureCause == .rateLimited { PostingLimitNotice() }
          StatusRow(
            tone: .unknown,
            Text(
              "The next part may already be on X. Later parts have not been sent. Confirm this part before continuing."
            ))
        }
      }
    } stop: {
      if snapshot.phase.isRunning {
        Button("Stop after current part", action: stop).disabled(snapshot.stopping)
          .buttonStyle(.borderless).overhangingTarget()
          .accessibilityIdentifier(stopIdentifier)
      }
    }.font(.footnote).accessibilityElement(children: .contain)
      .accessibilityIdentifier("draft-thread-progress")
  }
}
