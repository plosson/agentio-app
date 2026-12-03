import AppKit
import Foundation
import Testing
@testable import CompanionUI

/// The fragment's fields, `passkey-handoff?challenge=…&state=…`.
func handoffFields(_ url: URL) -> [String: String] {
    guard let fragment = url.fragment, fragment.hasPrefix("passkey-handoff?"),
          let items = URLComponents(string: "x:?" + fragment.dropFirst("passkey-handoff?".count))?.queryItems else { return [:] }
    return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, _ in "duplicate" })
}

func isBase64URL(_ text: String, count: Int) -> Bool {
    text.count == count && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
}

struct MakeHandoffTests {
    @Test func theSheetOpensTheHubsPageWithAChallengeAndStateOnly() throws {
        let handoff = try #require(makeHandoff(hub: URL(string: "https://h.example")!))
        let fragment = try #require(handoff.url.fragment)
        #expect(fragment.wholeMatch(of: /passkey-handoff\?challenge=[A-Za-z0-9_-]{43}&state=[A-Za-z0-9_-]{22}/) != nil)
        #expect(handoff.url.absoluteString.hasPrefix("https://h.example/ui#passkey-handoff?challenge="))
        #expect(handoff.url.query == nil)
        let fields = handoffFields(handoff.url)
        #expect(Set(fields.keys) == ["challenge", "state"])
        #expect(fields["state"] == handoff.state)
        // PKCE: the challenge is SHA-256 of the verifier, and the verifier stays in the app.
        #expect(fields["challenge"] == pkceChallenge(handoff.verifier))
        #expect(isBase64URL(handoff.verifier, count: 43))
        #expect(isBase64URL(handoff.state, count: 22))
        #expect(!handoff.url.absoluteString.contains(handoff.verifier))
    }

    @Test func theChallengeIsTheRFC7636Example() {
        #expect(pkceChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test(arguments: [
        ("https://h.example/", "https://h.example/ui"),
        ("http://127.0.0.1:7890", "http://127.0.0.1:7890/ui"),
        ("http://127.0.0.1:7890/", "http://127.0.0.1:7890/ui"),
        // The page's own query and fragment (an approval's `#authorize=`) do not carry over.
        ("https://h.example/prefix/?x=1#authorize=AB-CD", "https://h.example/prefix/ui"),
    ])
    func theSheetsPageIsUnderTheHub(hub: String, page: String) throws {
        let handoff = try #require(makeHandoff(hub: URL(string: hub)!))
        #expect(handoff.url.absoluteString.hasPrefix(page + "#passkey-handoff?challenge="))
        #expect(!handoff.url.absoluteString.contains("authorize"))
        #expect(!handoff.url.absoluteString.contains("x=1"))
    }

    @Test(arguments: ["file:///Users/x/ui", "javascript:alert(1)", "agentio-companion://passkey", "data:text/html,hi", "https:///ui", "ftp://h.example"])
    func onlyAnHttpHubGetsASheet(hub: String) {
        #expect(makeHandoff(hub: URL(string: hub)!) == nil)
    }

    @Test func eachCallHasItsOwnVerifierAndState() throws {
        let handoffs = try (0..<64).map { _ in try #require(makeHandoff(hub: URL(string: "https://h.example")!)) }
        #expect(Set(handoffs.map(\.verifier)).count == 64)
        #expect(Set(handoffs.map(\.state)).count == 64)
        #expect(Set(handoffs.map(\.url)).count == 64)
    }
}

struct HandoffResultTests {
    let state = "AAAAAAAAAAAAAAAAAAAAAA"
    let code = String(repeating: "a", count: 40) + "-_Z"

    func result(_ callback: String) -> PasskeyHandoffResult { handoffResult(callback: URL(string: callback)!, state: state) }
    let invalid = PasskeyHandoffResult.failed(PasskeyHandoffMessage.invalid)

    @Test func aCodeWithItsStateIsTheCode() {
        #expect(result("agentio-companion://passkey?code=\(code)&state=\(state)") == .code(code))
        #expect(result("agentio-companion://passkey?state=\(state)&code=\(code)") == .code(code))
        // Schemes and hosts are case-insensitive.
        #expect(result("AGENTIO-COMPANION://PassKey?code=\(code)&state=\(state)") == .code(code))
    }

    @Test func cancelledWithItsStateIsCancelled() {
        #expect(result("agentio-companion://passkey?error=cancelled&state=\(state)") == .cancelled)
    }

    @Test func anotherErrorIsAFailureThatDoesNotQuoteIt() {
        let outcome = result("agentio-companion://passkey?error=%3Cscript%3E&state=\(state)")
        #expect(outcome == .failed(PasskeyHandoffMessage.failed))
    }

    @Test(arguments: [
        // Another scheme or host.
        "https://passkey?code=CODE&state=STATE", "agentio-companion-evil://passkey?code=CODE&state=STATE",
        "agentio://passkey?code=CODE&state=STATE", "agentio-companion://evil?code=CODE&state=STATE",
        "agentio-companion://passkey.evil.example?code=CODE&state=STATE",
        "agentio-companion://u:p@passkey?code=CODE&state=STATE", "agentio-companion://passkey:1?code=CODE&state=STATE",
        "agentio-companion://passkey/x?code=CODE&state=STATE", "agentio-companion://passkey?code=CODE&state=STATE#more",
        "agentio-companion:passkey?code=CODE&state=STATE",
        // A wrong, missing, empty or repeated state.
        "agentio-companion://passkey?code=CODE&state=BBBBBBBBBBBBBBBBBBBBBB", "agentio-companion://passkey?code=CODE",
        "agentio-companion://passkey?code=CODE&state=", "agentio-companion://passkey?code=CODE&state",
        "agentio-companion://passkey?code=CODE&state=STATE&state=STATE",
        "agentio-companion://passkey?code=CODE&state=STATEx", "agentio-companion://passkey?code=CODE&State=STATE",
        "agentio-companion://passkey?error=cancelled&state=BBBBBBBBBBBBBBBBBBBBBB", "agentio-companion://passkey?error=cancelled",
        // A missing, malformed or repeated code.
        "agentio-companion://passkey?state=STATE", "agentio-companion://passkey?code=&state=STATE",
        "agentio-companion://passkey?code&state=STATE",
        "agentio-companion://passkey?code=\(String(repeating: "a", count: 42))&state=STATE",
        "agentio-companion://passkey?code=\(String(repeating: "a", count: 44))&state=STATE",
        "agentio-companion://passkey?code=\(String(repeating: "a", count: 42))%2B&state=STATE",
        "agentio-companion://passkey?code=\(String(repeating: "a", count: 42))=&state=STATE",
        "agentio-companion://passkey?code=\(String(repeating: "a", count: 41))%0A&state=STATE",
        "agentio-companion://passkey?code=CODE&code=CODE&state=STATE",
        // Extra params, or a code and an error at once.
        "agentio-companion://passkey?code=CODE&state=STATE&verifier=x", "agentio-companion://passkey?code=CODE&state=STATE&x",
        "agentio-companion://passkey?code=CODE&error=cancelled&state=STATE",
        "agentio-companion://passkey?error=cancelled&state=STATE&next=https://evil.example",
        "agentio-companion://passkey", "agentio-companion://passkey?",
    ])
    func anythingElseIsInvalid(template: String) {
        let callback = template.replacingOccurrences(of: "CODE", with: code).replacingOccurrences(of: "STATE", with: state)
        #expect(result(callback) == invalid, "callback: \(callback)")
    }

    @Test func anEmptyExpectedStateMatchesNothing() {
        #expect(handoffResult(callback: URL(string: "agentio-companion://passkey?code=\(code)&state=")!, state: "") == invalid)
    }
}

struct HandoffReplyTests {
    func object(_ json: String) throws -> [String: String] {
        try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
    }

    @Test func aCodeComesWithItsVerifierOnly() throws {
        let reply = handoffReply(.code("c0de"), verifier: "v3r")
        #expect(reply == #"{"code":"c0de","verifier":"v3r"}"#)
    }

    @Test func cancelledAndFailuresCarryNoVerifier() throws {
        #expect(handoffReply(.cancelled, verifier: "secret") == #"{"cancelled":true}"#)
        let failed = handoffReply(.failed(#"a "quoted" </script> message"#), verifier: "secret")
        #expect(try object(failed) == ["error": #"a "quoted" </script> message"#])
        #expect(!failed.contains("secret"))
    }
}

/// A browser sheet that stays open until the test ends it. Every start is recorded, even one
/// that reports no sheet, so a test can still call its completion, as a misbehaving framework might.
@MainActor final class FakeSessions: WebAuthenticationSessionStarting {
    var opened: [(url: URL, scheme: String, window: NSWindow?)] = []
    var completions: [@MainActor (WebAuthenticationOutcome) -> Void] = []
    /// What `start` returns.
    var opens = true
    /// An outcome to complete with inside `start`, before it returns.
    var completesAtOnce: WebAuthenticationOutcome?

    func start(url: URL, callbackScheme: String, window: NSWindow?,
               completion: @escaping @MainActor (WebAuthenticationOutcome) -> Void) -> Bool {
        opened.append((url, callbackScheme, window))
        completions.append(completion)
        if let completesAtOnce { completion(completesAtOnce) }
        return opens
    }

    /// The callback the hub's page would send for the latest sheet.
    func callback(code: String) -> URL {
        URL(string: "agentio-companion://passkey?code=\(code)&state=\(handoffFields(opened.last!.url)["state"]!)")!
    }
}

@MainActor
struct PasskeySignInTests {
    let hub = URL(string: "https://h.example/")!
    let code = String(repeating: "Q", count: 43)

    @Test func theSheetsCodeComesBackWithTheVerifierOfItsChallenge() throws {
        let sessions = FakeSessions()
        let signIn = PasskeySignIn(sessions: sessions)
        let window = NSWindow()
        var replies: [String?] = []
        signIn.start(hub: hub, window: window) { replies.append($0) }
        #expect(replies.isEmpty)
        #expect(sessions.opened.count == 1)
        #expect(sessions.opened[0].scheme == "agentio-companion")
        #expect(sessions.opened[0].window === window)
        sessions.completions[0](.callback(sessions.callback(code: code)))
        let reply = try #require(replies.first ?? nil)
        let object = try #require(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: String])
        #expect(Set(object.keys) == ["code", "verifier"])
        #expect(object["code"] == code)
        #expect(pkceChallenge(object["verifier"]!) == handoffFields(sessions.opened[0].url)["challenge"])
        #expect(replies.count == 1)
    }

    @Test func aSecondCallWhileTheSheetIsOpenIsRefusedAndTheFirstStillAnswers() throws {
        let sessions = FakeSessions()
        let signIn = PasskeySignIn(sessions: sessions)
        var first: [String?] = []
        var second: [String?] = []
        signIn.start(hub: hub, window: nil) { first.append($0) }
        signIn.start(hub: hub, window: nil) { second.append($0) }
        #expect(sessions.opened.count == 1)
        #expect(second == [#"{"error":"\#(PasskeyHandoffMessage.busy)"}"#])
        #expect(first.isEmpty)
        sessions.completions[0](.cancelled)
        #expect(first == [#"{"cancelled":true}"#])
        // Closed: the next call opens a new sheet, with a new state.
        var third: [String?] = []
        signIn.start(hub: hub, window: nil) { third.append($0) }
        #expect(sessions.opened.count == 2)
        #expect(handoffFields(sessions.opened[0].url)["state"] != handoffFields(sessions.opened[1].url)["state"])
        #expect(third.isEmpty)
    }

    @Test func aCallbackForAnEarlierSheetIsRefused() throws {
        let sessions = FakeSessions()
        let signIn = PasskeySignIn(sessions: sessions)
        var replies: [String?] = []
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        let stale = sessions.callback(code: code)
        sessions.completions[0](.cancelled)
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        sessions.completions[1](.callback(stale))
        #expect(replies == [#"{"cancelled":true}"#, #"{"error":"\#(PasskeyHandoffMessage.invalid)"}"#])
        #expect(replies.allSatisfy { !($0 ?? "").contains(code) })
    }

    @Test func aFailedSheetIsAnErrorAndFreesTheNextCall() {
        let sessions = FakeSessions()
        let signIn = PasskeySignIn(sessions: sessions)
        var replies: [String?] = []
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        sessions.completions[0](.failed)
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        #expect(replies == [#"{"error":"\#(PasskeyHandoffMessage.failed)"}"#])
        #expect(sessions.opened.count == 2)
    }

    @Test func aSheetThatCannotOpenIsAnErrorAndDoesNotBlockTheNextCall() {
        let sessions = FakeSessions()
        sessions.opens = false
        let signIn = PasskeySignIn(sessions: sessions)
        var replies: [String?] = []
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        #expect(replies == [#"{"error":"\#(PasskeyHandoffMessage.notStarted)"}"#])
        sessions.opens = true
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        #expect(sessions.opened.count == 2)
        #expect(replies.count == 1)
    }

    @Test func aSheetThatCannotOpenButCompletesAnywayAnswersOnce() {
        let sessions = FakeSessions()
        sessions.opens = false
        let signIn = PasskeySignIn(sessions: sessions)
        var replies: [String?] = []
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        sessions.completions[0](.callback(sessions.callback(code: code)))
        sessions.completions[0](.cancelled)
        #expect(replies == [#"{"error":"\#(PasskeyHandoffMessage.notStarted)"}"#])
    }

    @Test func aCompletionInsideAFailedStartAnswersOnce() {
        let sessions = FakeSessions()
        sessions.opens = false
        sessions.completesAtOnce = .cancelled
        let signIn = PasskeySignIn(sessions: sessions)
        var replies: [String?] = []
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        #expect(replies == [#"{"cancelled":true}"#])
        // Nothing is left open.
        sessions.opens = true
        sessions.completesAtOnce = nil
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        #expect(replies.count == 1)
        #expect(sessions.opened.count == 2)
    }

    @Test func aLateCompletionOfAnOldSheetNeitherAnswersNorClosesTheNewOne() {
        let sessions = FakeSessions()
        sessions.opens = false
        let signIn = PasskeySignIn(sessions: sessions)
        var first: [String?] = []
        signIn.start(hub: hub, window: nil) { first.append($0) }
        sessions.opens = true
        var second: [String?] = []
        signIn.start(hub: hub, window: nil) { second.append($0) }
        // The first, failed start completes late, with the second sheet's own callback even.
        sessions.completions[0](.callback(sessions.callback(code: code)))
        sessions.completions[0](.cancelled)
        #expect(first == [#"{"error":"\#(PasskeyHandoffMessage.notStarted)"}"#])
        #expect(second.isEmpty)
        // The second sheet is still the open one.
        var third: [String?] = []
        signIn.start(hub: hub, window: nil) { third.append($0) }
        #expect(third == [#"{"error":"\#(PasskeyHandoffMessage.busy)"}"#])
        #expect(sessions.opened.count == 2)
        sessions.completions[1](.cancelled)
        #expect(second == [#"{"cancelled":true}"#])
    }

    @Test func aSheetThatCompletesTwiceAnswersOnce() {
        let sessions = FakeSessions()
        let signIn = PasskeySignIn(sessions: sessions)
        var replies: [String?] = []
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        sessions.completions[0](.cancelled)
        signIn.start(hub: hub, window: nil) { replies.append($0) }
        sessions.completions[0](.failed)
        #expect(replies == [#"{"cancelled":true}"#])
        sessions.completions[1](.failed)
        #expect(replies == [#"{"cancelled":true}"#, #"{"error":"\#(PasskeyHandoffMessage.failed)"}"#])
    }

    @Test func aHubThatIsNotHttpOpensNoSheet() {
        let sessions = FakeSessions()
        let signIn = PasskeySignIn(sessions: sessions)
        var replies: [String?] = []
        signIn.start(hub: URL(string: "file:///etc/")!, window: nil) { replies.append($0) }
        #expect(sessions.opened.isEmpty)
        #expect(replies == [#"{"error":"\#(PasskeyHandoffMessage.notStarted)"}"#])
    }
}
