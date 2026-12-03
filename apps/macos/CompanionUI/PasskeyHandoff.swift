import AppKit
import AuthenticationServices
import CryptoKit
import Foundation

// Passkey sign-in through a browser sheet. WKWebView cannot use WebAuthn for the
// owner's own hub domain, so the app opens the hub's page in an
// ASWebAuthenticationSession, which can. That page unlocks with the passkey and
// comes back to `agentio-companion://passkey?code=…&state=…`; the bridge hands the
// code and its PKCE verifier to the vault page, which redeems them at the hub.

/// The scheme the sheet's page comes back to; the host is `passkeyCallbackHost`.
let passkeyCallbackScheme = "agentio-companion"
let passkeyCallbackHost = "passkey"

/// What a passkey sign-in ended with.
enum PasskeyHandoffResult: Equatable, Sendable {
    /// The one-time code the hub minted; the page redeems it with the verifier.
    case code(String)
    case cancelled
    /// A fixed message for the page's error line; it never quotes the callback.
    case failed(String)
}

/// The fixed messages of a failed passkey sign-in.
enum PasskeyHandoffMessage {
    static let busy = "A passkey sign-in is already open."
    static let notStarted = "The passkey sign-in could not open. Use the passphrase instead."
    static let failed = "The passkey sign-in failed. Use the passphrase instead."
    static let invalid = "The passkey sign-in came back invalid."
}

/// `count` random bytes, base64url without padding.
private func randomBase64URL(bytes count: Int) -> String {
    var generator = SystemRandomNumberGenerator()
    return base64URL(Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

/// The PKCE challenge of a verifier: base64url(SHA-256(verifier)).
func pkceChallenge(_ verifier: String) -> String {
    base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
}

/// The sheet's page, `<hub>/ui#passkey-handoff?challenge=…&state=…`, with a new verifier
/// (32 random bytes) and state (16 random bytes). The verifier never goes to the sheet.
/// Nil for a hub that is not an http(s) URL with a host.
func makeHandoff(hub: URL) -> (url: URL, verifier: String, state: String)? {
    guard var components = URLComponents(url: hub, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
          components.host?.isEmpty == false else { return nil }
    let verifier = randomBase64URL(bytes: 32)
    let state = randomBase64URL(bytes: 16)
    components.query = nil
    components.path = (components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path) + "/ui"
    // base64url needs no escaping in a fragment.
    components.percentEncodedFragment = "passkey-handoff?challenge=\(pkceChallenge(verifier))&state=\(state)"
    guard let url = components.url else { return nil }
    return (url, verifier, state)
}

/// The result the sheet came back with: `agentio-companion://passkey` with exactly
/// `code` (43 characters of base64url) and `state`, or `error=cancelled` and `state`.
/// Anything else, or a state other than `state`, is invalid.
func handoffResult(callback: URL, state: String) -> PasskeyHandoffResult {
    let invalid = PasskeyHandoffResult.failed(PasskeyHandoffMessage.invalid)
    guard let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
          components.scheme?.lowercased() == passkeyCallbackScheme,
          components.host?.lowercased() == passkeyCallbackHost,
          components.user == nil, components.password == nil, components.port == nil,
          components.path.isEmpty, components.fragment == nil,
          let items = components.queryItems else { return invalid }
    var fields: [String: String] = [:]
    for item in items {
        guard let value = item.value, fields.updateValue(value, forKey: item.name) == nil else { return invalid }
    }
    guard !state.isEmpty, fields["state"] == state else { return invalid }
    switch Set(fields.keys) {
    case ["code", "state"]:
        let code = fields["code"]!
        guard code.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil else { return invalid }
        return .code(code)
    case ["error", "state"]:
        return fields["error"] == "cancelled" ? .cancelled : .failed(PasskeyHandoffMessage.failed)
    default:
        return invalid
    }
}

/// The bridge's answer to `passkeySignIn()`, a JSON string: `{"code","verifier"}`,
/// `{"cancelled":true}` or `{"error":…}`.
func handoffReply(_ result: PasskeyHandoffResult, verifier: String) -> String {
    let object: [String: Any] = switch result {
    case .code(let code): ["code": code, "verifier": verifier]
    case .cancelled: ["cancelled": true]
    case .failed(let message): ["error": message]
    }
    let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return data.map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"\#(PasskeyHandoffMessage.failed)"}"#
}

/// How a browser sheet ended.
enum WebAuthenticationOutcome: Equatable, Sendable {
    case callback(URL)
    case cancelled
    case failed
}

/// Opens a browser sheet on `url` until it reaches `callbackScheme`; tests fake it.
@MainActor protocol WebAuthenticationSessionStarting: AnyObject {
    /// False when no sheet opened. `completion` should then never run, and otherwise run once;
    /// `PasskeySignIn` answers once either way.
    func start(url: URL, callbackScheme: String, window: NSWindow?,
               completion: @escaping @MainActor (WebAuthenticationOutcome) -> Void) -> Bool
}

/// The real sheet: an ephemeral ASWebAuthenticationSession, on `window` or else the key window.
/// With neither, no sheet opens.
@MainActor final class SystemWebAuthenticationSessions: WebAuthenticationSessionStarting {
    /// The sheet under way, kept until it ends (a released session closes; its anchor is weak).
    private var running: (id: Int, session: ASWebAuthenticationSession, anchor: SheetAnchor)?
    private var lastID = 0

    func start(url: URL, callbackScheme: String, window: NSWindow?,
               completion: @escaping @MainActor (WebAuthenticationOutcome) -> Void) -> Bool {
        guard let anchor = window ?? NSApp.keyWindow else { return false }
        lastID += 1
        let id = lastID
        // `callback:` would need macOS 14.4; the app targets 14.0.
        // Nonisolated: AuthenticationServices may call it off the main thread.
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { @Sendable callback, error in
            let outcome: WebAuthenticationOutcome =
                if let callback { .callback(callback) }
                else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { .cancelled }
                else { .failed }
            Task { @MainActor [weak self] in
                if self?.running?.id == id { self?.running = nil }
                completion(outcome)
            }
        }
        let provider = SheetAnchor(window: anchor)
        session.prefersEphemeralWebBrowserSession = true
        session.presentationContextProvider = provider
        running = (id, session, provider)
        guard session.start() else {
            if running?.id == id { running = nil }
            return false
        }
        return true
    }
}

/// Presents a sheet on one window.
private final class SheetAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    let window: NSWindow

    init(window: NSWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}

/// The bridge's `passkeySignIn()`: one sheet at a time, and each call answered once.
@MainActor final class PasskeySignIn {
    private let sessions: any WebAuthenticationSessionStarting
    private var lastSheet = 0
    /// The sheet that is open; only it may answer, so a late or second completion does nothing.
    private var openSheet: Int?

    init(sessions: any WebAuthenticationSessionStarting = SystemWebAuthenticationSessions()) {
        self.sessions = sessions
    }

    /// Open the sheet on `hub` over `window`; `reply` gets `handoffReply`'s JSON once it ends.
    func start(hub: URL, window: NSWindow?, reply: @escaping @MainActor (String?) -> Void) {
        guard openSheet == nil else { return reply(handoffReply(.failed(PasskeyHandoffMessage.busy), verifier: "")) }
        guard let handoff = makeHandoff(hub: hub) else {
            return reply(handoffReply(.failed(PasskeyHandoffMessage.notStarted), verifier: ""))
        }
        lastSheet += 1
        let sheet = lastSheet
        openSheet = sheet
        let answer: @MainActor (PasskeyHandoffResult) -> Void = { result in
            guard self.openSheet == sheet else { return }
            self.openSheet = nil
            reply(handoffReply(result, verifier: handoff.verifier))
        }
        let started = sessions.start(url: handoff.url, callbackScheme: passkeyCallbackScheme, window: window) { outcome in
            let result: PasskeyHandoffResult = switch outcome {
            case .callback(let url): handoffResult(callback: url, state: handoff.state)
            case .cancelled: .cancelled
            case .failed: .failed(PasskeyHandoffMessage.failed)
            }
            answer(result)
        }
        if !started { answer(.failed(PasskeyHandoffMessage.notStarted)) }
    }
}
