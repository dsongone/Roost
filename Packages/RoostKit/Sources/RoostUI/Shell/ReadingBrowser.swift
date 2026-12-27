/// Decision table for `ReadingBrowserPresenter.Host.synchronize()`, ensuring a transient
/// modal dismissal or presentation never permanently strands `ReadingBrowser.request`.
package nonisolated enum BrowserPresentationSync: Sendable {
  package enum Action: Equatable, Sendable {
    case close
    case alreadyPresented
    case present
    case awaitTransitionCoordinator
    case scheduleFallbackRetry
    case clearStrandedRequest
  }

  package static let maxFallbackAttempts = 40

  package static func nextAction(
    hasRequest: Bool,
    hasSafari: Bool,
    hasWindowPresenter: Bool,
    presenterTransitioning: Bool,
    hasTransitionCoordinator: Bool,
    fallbackAttempts: Int
  ) -> Action {
    guard hasRequest else { return .close }
    guard !hasSafari else { return .alreadyPresented }
    guard hasWindowPresenter else {
      return fallbackAttempts < maxFallbackAttempts
        ? .scheduleFallbackRetry : .clearStrandedRequest
    }
    if presenterTransitioning {
      if hasTransitionCoordinator { return .awaitTransitionCoordinator }
      return fallbackAttempts < maxFallbackAttempts
        ? .scheduleFallbackRetry : .clearStrandedRequest
    }
    return .present
  }
}

#if canImport(UIKit)
  import Observation
  import RoostIdentity
  import SafariServices
  import SwiftUI

  @MainActor @Observable
  final class ReadingBrowser {
    struct Request: Equatable {
      let url: URL
      let owner: AccountRef
    }
    private(set) var request: Request?
    func open(_ url: URL, owner: AccountRef, inApp: Bool) {
      guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
        return
      }
      if inApp {
        guard request == nil else { return }
        request = Request(url: url, owner: owner)
      } else {
        UIApplication.shared.open(url)
      }
    }
    func clear() { request = nil }
  }

  struct BrowserOpener {
    let open: @MainActor (URL) -> Void
  }

  /// Safari is presented modally from this scene's window, including when a gallery is open.
  /// The empty host never embeds Safari or reads its cookies or page contents.
  struct ReadingBrowserPresenter: UIViewControllerRepresentable {
    let browser: ReadingBrowser
    func makeUIViewController(context: Context) -> Host {
      Host(browser: browser)
    }
    func updateUIViewController(_ host: Host, context: Context) { host.synchronize() }
    static func dismantleUIViewController(_ host: Host, coordinator: Void) {
      host.teardown()
    }

    final class Host: UIViewController, SFSafariViewControllerDelegate {
      let browser: ReadingBrowser
      private var safari: SFSafariViewController?
      private var awaitingTransition = false
      private var fallbackTask: Task<Void, Never>?
      private var fallbackAttempts = 0

      init(browser: ReadingBrowser) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
      }
      required init?(coder: NSCoder) { nil }
      deinit { fallbackTask?.cancel() }

      override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        synchronize()
      }

      func synchronize() {
        var topPresenter = view.window?.rootViewController
        while let presented = topPresenter?.presentedViewController {
          topPresenter = presented
        }
        let transitioning =
          topPresenter.map { $0.isBeingDismissed || $0.isBeingPresented } ?? false
        let coordinator =
          topPresenter?.transitionCoordinator
          ?? topPresenter?.presentingViewController?.transitionCoordinator
        switch BrowserPresentationSync.nextAction(
          hasRequest: browser.request != nil,
          hasSafari: safari != nil,
          hasWindowPresenter: topPresenter != nil,
          presenterTransitioning: transitioning,
          hasTransitionCoordinator: coordinator != nil,
          fallbackAttempts: fallbackAttempts
        ) {
        case .close:
          cancelPendingRetry()
          close(animated: true)
        case .alreadyPresented:
          cancelPendingRetry()
        case .awaitTransitionCoordinator:
          guard !awaitingTransition, let coordinator else { return }
          awaitingTransition = true
          fallbackTask?.cancel()
          fallbackTask = nil
          coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            Task { @MainActor [weak self] in
              guard let self else { return }
              self.awaitingTransition = false
              self.synchronize()
            }
          }
        case .scheduleFallbackRetry:
          guard fallbackTask == nil else { return }
          fallbackAttempts += 1
          fallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled else { return }
            self.fallbackTask = nil
            self.synchronize()
          }
        case .clearStrandedRequest:
          cancelPendingRetry()
          browser.clear()
        case .present:
          guard let request = browser.request, let presenter = topPresenter else { return }
          cancelPendingRetry()
          let controller = SFSafariViewController(url: request.url)
          controller.delegate = self
          safari = controller
          presenter.present(controller, animated: true)
        }
      }

      private func cancelPendingRetry() {
        awaitingTransition = false
        fallbackAttempts = 0
        fallbackTask?.cancel()
        fallbackTask = nil
      }

      /// Done already slides Safari away; it is only forgotten here, so nothing cuts that
      /// slide short.
      func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        if safari === controller { safari = nil }
        cancelPendingRetry()
        browser.clear()
      }

      /// Closes Safari for the app (another account, a cleared request) with the system's
      /// slide; only taking the host down closes it at once.
      func close(animated: Bool) {
        guard let safari else { return }
        self.safari = nil
        if safari.presentingViewController != nil, !safari.isBeingDismissed {
          safari.dismiss(animated: animated)
        }
      }

      func teardown() {
        let hadUnpresentedRequest = safari == nil && browser.request != nil
        cancelPendingRetry()
        close(animated: false)
        if hadUnpresentedRequest {
          browser.clear()
        }
      }
    }
  }
#endif
