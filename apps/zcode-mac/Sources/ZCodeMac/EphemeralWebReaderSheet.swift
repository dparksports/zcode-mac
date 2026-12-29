import AppKit
import Observation
import SwiftUI
import WebKit

@MainActor
@Observable
final class EphemeralWebReaderState {
  var urlText: String
  var currentTitle: String = ""
  var isLoading: Bool = false
  var statusNote: String?
  weak var webView: WKWebView?

  init(initialURL: String) {
    self.urlText = initialURL
  }
}

/// Private, zero-persistence in-app web reader powered by `WKWebsiteDataStore.nonPersistent()`.
/// No Brave/Chrome/Safari security settings are ever touched; cookies & session vanish automatically on close.
struct EphemeralWebReaderSheet: View {
  @Bindable var state: EphemeralWebReaderState
  let onShareText: (_ url: String, _ title: String, _ text: String) -> Void
  let onClose: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Label("Ephemeral Reader", systemImage: "lock.shield")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.green)

        HStack(spacing: 2) {
          Button {
            state.webView?.goBack()
          } label: {
            Image(systemName: "chevron.left")
          }
          .buttonStyle(.borderless)
          .controlSize(.small)
          .help("Back")

          Button {
            state.webView?.goForward()
          } label: {
            Image(systemName: "chevron.right")
          }
          .buttonStyle(.borderless)
          .controlSize(.small)
          .help("Forward")

          Button {
            state.webView?.reload()
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .buttonStyle(.borderless)
          .controlSize(.small)
          .help("Reload")
        }

        TextField("https://example.com", text: $state.urlText)
          .textFieldStyle(.roundedBorder)
          .onSubmit { loadCurrentURL() }

        Button("Go") {
          loadCurrentURL()
        }
        .controlSize(.small)

        if state.isLoading {
          ProgressView().controlSize(.small)
        }
      }
      .padding(12)

      Divider()

      EphemeralWKWebViewContainer(state: state)
        .frame(maxWidth: .infinity, maxHeight: .infinity)

      Divider()

      HStack(spacing: 10) {
        Text("Private session — cookies & cache are wiped automatically when you close this window.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .lineLimit(1)

        Spacer()

        if let note = state.statusNote {
          Text(note)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.green)
        }

        Button("Close & Clear") {
          state.webView?.stopLoading()
          state.webView = nil
          onClose()
        }
        .controlSize(.small)

        Button {
          extractAndShare(closeAfter: false)
        } label: {
          Label("Share Page Text", systemImage: "square.and.arrow.down")
        }
        .controlSize(.small)

        Button {
          extractAndShare(closeAfter: true)
        } label: {
          Label("Share & Close", systemImage: "checkmark.shield")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
      .padding(12)
    }
    .frame(minWidth: 820, minHeight: 560)
  }

  private func loadCurrentURL() {
    var trimmed = state.urlText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if !trimmed.contains("://") {
      trimmed = "https://\(trimmed)"
      state.urlText = trimmed
    }
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    else {
      state.statusNote = "Enter a valid http/https URL"
      return
    }
    state.statusNote = nil
    state.webView?.load(URLRequest(url: url))
  }

  private func extractAndShare(closeAfter: Bool = false) {
    guard let webView = state.webView else { return }
    let currentURL = webView.url?.absoluteString ?? state.urlText
    let currentTitle = webView.title ?? state.currentTitle
    webView.evaluateJavaScript("document.body ? document.body.innerText : ''") { value, error in
      Task { @MainActor in
        if let error {
          state.statusNote = error.localizedDescription
          return
        }
        let text = String(((value as? String) ?? "").prefix(32_000))
        onShareText(currentURL, currentTitle, text)
        if closeAfter {
          state.webView?.stopLoading()
          state.webView = nil
          onClose()
        } else {
          state.statusNote = "Shared to chat ✓"
        }
      }
    }
  }
}

private struct EphemeralWKWebViewContainer: NSViewRepresentable {
  @Bindable var state: EphemeralWebReaderState

  func makeCoordinator() -> Coordinator {
    Coordinator(state: state)
  }

  func makeNSView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = context.coordinator
    state.webView = webView
    if let url = URL(string: state.urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    {
      webView.load(URLRequest(url: url))
    }
    return webView
  }

  func updateNSView(_ nsView: WKWebView, context: Context) {}

  final class Coordinator: NSObject, WKNavigationDelegate {
    private let state: EphemeralWebReaderState

    init(state: EphemeralWebReaderState) {
      self.state = state
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
      Task { @MainActor in
        state.isLoading = true
        state.statusNote = nil
      }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      Task { @MainActor in
        state.isLoading = false
        state.urlText = webView.url?.absoluteString ?? state.urlText
        state.currentTitle = webView.title ?? ""
      }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      Task { @MainActor in
        state.isLoading = false
        state.statusNote = error.localizedDescription
      }
    }
  }
}
