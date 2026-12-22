import Foundation
import Testing
@testable import KanbanCodeRemoteKit

@Suite("AWS device-code sign-in")
struct AwsSsoSignInTests {
    private let started = Date(timeIntervalSince1970: 1_800_000_000)

    /// What `aws sso login --sso-session langwatch-sso --use-device-code
    /// --no-browser` (aws-cli 2.27.49) printed on the Mac, request_uri cut.
    /// This sign-in page carries the code in its request_uri, so both
    /// links are the same.
    private let printed = """
    Browser will not be automatically opened.
    Please visit the following URL:

    https://eu-central-1.signin.aws/platform/authorize?request_uri=urn%3Aietf%3Aparams%3Aoauth%3Arequest_uri%3AAAAAD&identitystore_id=d-996762307f

    Then enter the code:

    WZWS-CXMM

    Alternatively, you may visit the following URL which will autofill the code upon loading:
    https://eu-central-1.signin.aws/platform/authorize?request_uri=urn%3Aietf%3Aparams%3Aoauth%3Arequest_uri%3AAAAAD&identitystore_id=d-996762307f

    """

    @Test func readsThePageTheCodeAndTheFilledInPage() throws {
        let signIn = try #require(AwsSso.deviceSignIn(output: printed, session: "langwatch-sso", startedAt: started))
        #expect(signIn.session == "langwatch-sso")
        #expect(signIn.userCode == "WZWS-CXMM")
        #expect(signIn.verificationUri.hasPrefix("https://eu-central-1.signin.aws/platform/authorize?request_uri="))
        #expect(signIn.verificationUriComplete == signIn.verificationUri)
        #expect(signIn.openURL == signIn.verificationUriComplete)
        #expect(signIn.expiresAt == started.addingTimeInterval(600))
        #expect(signIn.state == .waiting)
    }

    @Test func waitsForTheCodeWhileTheCliIsStillPrinting() {
        let firstWrite = """
        Browser will not be automatically opened.
        Please visit the following URL:

        https://device.sso.eu-central-1.amazonaws.com/

        """
        #expect(AwsSso.deviceSignIn(output: firstWrite, session: "s", startedAt: started) == nil)
        #expect(AwsSso.deviceSignIn(output: "", session: "s", startedAt: started) == nil)
        // The CLI stopped printing: the page alone still lets the owner in.
        let pageOnly = AwsSso.deviceSignIn(output: firstWrite, session: "s", startedAt: started, complete: true)
        #expect(pageOnly?.openURL == "https://device.sso.eu-central-1.amazonaws.com/")
        #expect(pageOnly?.userCode == nil)
        #expect(AwsSso.deviceSignIn(output: "Error loading SSO Token", session: "s", startedAt: started, complete: true) == nil)
    }

    @Test func theDeviceLoginArgumentsPrintACodeInsteadOfOpeningTheBrowser() {
        #expect(AwsSso.deviceLoginArguments(profile: "lw-prod-sso", session: "langwatch-sso")
            == ["sso", "login", "--sso-session", "langwatch-sso", "--use-device-code", "--no-browser"])
        #expect(AwsSso.deviceLoginArguments(profile: "old", session: nil)
            == ["sso", "login", "--profile", "old", "--use-device-code", "--no-browser"])
        #expect(AwsSso.signInKey(profile: "lw-prod-sso", session: "langwatch-sso") == "langwatch-sso")
        #expect(AwsSso.signInKey(profile: "lw-dev-sso", session: "langwatch-sso") == "langwatch-sso")
        #expect(AwsSso.signInKey(profile: "old", session: nil) == "profile old")
    }

    @Test func howTheCliEnded() {
        let expires = started.addingTimeInterval(600)
        #expect(AwsSso.deviceLoginOutcome(exitCode: 0, stderr: "", expiresAt: expires, now: started.addingTimeInterval(60)) == .signedIn)
        #expect(AwsSso.deviceLoginOutcome(exitCode: 255, stderr: "", expiresAt: expires, now: expires) == .expired)
        #expect(AwsSso.deviceLoginOutcome(exitCode: 255, stderr: "The pending authorization to retrieve an SSO token has expired.",
                                          expiresAt: expires, now: started.addingTimeInterval(60)) == .expired)
        #expect(AwsSso.deviceLoginOutcome(exitCode: 255, stderr: "\nAccess denied by the user\n", expiresAt: expires,
                                          now: started.addingTimeInterval(60)) == .failed("Access denied by the user"))
    }

    @Test func theCardSaysWhatToDoInEachState() throws {
        let signIn = try #require(AwsSso.deviceSignIn(output: printed, session: "langwatch-sso", startedAt: started))
        #expect(signIn.isWaiting(now: started.addingTimeInterval(10)))
        #expect(signIn.status(now: started.addingTimeInterval(10)).contains("sign in to AWS"))
        // Past its time the code reads as expired even before the Mac says so.
        #expect(!signIn.isWaiting(now: started.addingTimeInterval(601)))
        #expect(signIn.status(now: started.addingTimeInterval(601)).contains("Approve again"))
        #expect(signIn.ended(.signedIn) == nil)
        #expect(signIn.ended(.expired)?.state == .expired)
        let failed = signIn.ended(.failed("Access denied"))
        #expect(failed?.state == .failed && failed?.failure == "Access denied")
        #expect(failed?.status().contains("Access denied") == true)
    }

    @Test func aRequestCarriesItsSignInToTheDevices() throws {
        let signIn = try #require(AwsSso.deviceSignIn(output: printed, session: "langwatch-sso", startedAt: started))
        let request = AttentionRequest(id: "vault_1", cardId: nil, kind: .vaultApproval, title: "t", body: "", ssoSignIn: signIn)
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(AttentionRequest.self, from: data).ssoSignIn == signIn)
        // A master from before device sign-ins sends none.
        let old = try JSONDecoder().decode(AttentionSsoResponse.self, from: Data(#"{"credentials":{}}"#.utf8))
        #expect(old.signIn == nil)
    }

    @Test func anApprovalHeldOnTheSignInIsNoError() {
        var state = AttentionAnswerState()
        let began = state.begin("vault_1", option: "Approve once")
        #expect(began)
        state.failed("vault_1", error: RemoteClientError.conflict(AttentionAnswerCopy.awaitingSsoSignIn))
        #expect(state.errors["vault_1"] == nil)
        #expect(!state.settled.contains("vault_1"))
        #expect(!state.isSending("vault_1"))
        // Approving again (a new code after one expired) is a tap away.
        let again = state.begin("vault_1", option: "Approve once")
        #expect(again)
    }
}
