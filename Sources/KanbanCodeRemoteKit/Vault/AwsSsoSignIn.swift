import Foundation

/// An AWS IAM Identity Center sign-in the Mac started with a device code
/// (`aws sso login --use-device-code --no-browser`) for an approved vault
/// request whose SSO session had expired. The owner finishes it in a
/// browser on any device, the phone included; the Mac's CLI then writes
/// the token and the approval goes through on its own.
public struct AwsSsoSignIn: Codable, Sendable, Equatable, Hashable {
    public enum State: String, Codable, Sendable {
        /// The code works: open the page and sign in.
        case waiting
        /// Nobody signed in before the code ran out.
        case expired
        /// The CLI stopped without a token, or the approval failed after it.
        case failed
    }

    /// The `sso_session` (or "profile <name>" for a profile without one).
    public var session: String
    /// The sign-in page, where the code is typed.
    public var verificationUri: String
    /// The same page with the code filled in.
    public var verificationUriComplete: String?
    /// The code the page shows, to check it matches.
    public var userCode: String?
    public var startedAt: Date
    public var expiresAt: Date
    public var state: State
    /// What went wrong, for `failed`.
    public var failure: String?

    public init(session: String, verificationUri: String, verificationUriComplete: String? = nil, userCode: String? = nil,
                startedAt: Date, expiresAt: Date, state: State = .waiting, failure: String? = nil) {
        self.session = session
        self.verificationUri = verificationUri
        self.verificationUriComplete = verificationUriComplete
        self.userCode = userCode
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.state = state
        self.failure = failure
    }

    /// The page to open: the one with the code filled in when there is one.
    public var openURL: String { verificationUriComplete ?? verificationUri }

    /// Waiting and the code still works at `now`.
    public func isWaiting(now: Date = Date()) -> Bool { state == .waiting && now < expiresAt }

    /// The same sign-in, ended as `outcome` says.
    public func ended(_ outcome: AwsSsoDeviceLogin.Outcome) -> AwsSsoSignIn? {
        var out = self
        switch outcome {
        case .signedIn: return nil
        case .expired: out.state = .expired
        case .failed(let text): out.state = .failed; out.failure = text
        }
        return out
    }

    /// The line a device shows under the sign-in, by its state.
    public func status(now: Date = Date()) -> String {
        switch state {
        case .waiting where now < expiresAt:
            return "Approved. The AWS sign-in on the Mac expired: sign in to AWS and the approval goes through on its own."
        case .waiting, .expired:
            return "The AWS sign-in code expired. Approve again for a new one."
        case .failed:
            return "The AWS sign-in did not finish: \(failure ?? "the sign-in stopped"). Approve again to retry."
        }
    }
}

/// A device-code sign-in running on the Mac: the code to show, and its end.
public struct AwsSsoDeviceLogin: Sendable {
    /// Starts the device-code sign-in of a profile's session, or joins the
    /// one already running for it.
    public typealias Start = @Sendable (_ profile: String, _ session: String?) async throws -> AwsSsoDeviceLogin

    public enum Outcome: Sendable, Equatable {
        case signedIn
        case expired
        case failed(String)
    }

    public var prompt: AwsSsoSignIn
    /// Waits for the sign-in to end.
    public var finished: @Sendable () async -> Outcome

    public init(prompt: AwsSsoSignIn, finished: @escaping @Sendable () async -> Outcome) {
        self.prompt = prompt
        self.finished = finished
    }
}

extension AwsSso {
    /// How long a device code works: the IAM Identity Center default
    /// (`expiresIn` 600). The CLI does not print it.
    public static let deviceCodeLifetime: TimeInterval = 600

    /// The key one sign-in runs under: every profile of a session shares it.
    public static func signInKey(profile: String, session: String?) -> String {
        session ?? "profile \(profile)"
    }

    /// The CLI arguments of the sign-in that prints a code for any device
    /// instead of opening the browser.
    public static func deviceLoginArguments(profile: String, session: String?) -> [String] {
        loginArguments(profile: profile, session: session) + ["--use-device-code", "--no-browser"]
    }

    /// The sign-in `aws sso login --use-device-code --no-browser` printed
    /// so far, nil until it printed the page. Its output:
    ///
    ///     Browser will not be automatically opened.
    ///     Please visit the following URL:
    ///
    ///     https://device.sso.eu-central-1.amazonaws.com/
    ///
    ///     Then enter the code:
    ///
    ///     ABCD-EFGH
    ///
    ///     Alternatively, you may visit the following URL which will autofill the code upon loading:
    ///     https://device.sso.eu-central-1.amazonaws.com/?user_code=ABCD-EFGH
    ///
    /// Nil while the code or the filled-in page is still to come, unless
    /// `complete` (the CLI stopped printing): then the page alone will do.
    public static func deviceSignIn(output: String, session: String, startedAt: Date,
                                    complete: Bool = false) -> AwsSsoSignIn? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        func value(after marker: (String) -> Bool, where accept: (String) -> Bool) -> String? {
            guard let start = lines.firstIndex(where: marker) else { return nil }
            return lines[(start + 1)...].first { !$0.isEmpty }.flatMap { accept($0) ? $0 : nil }
        }
        let isURL: (String) -> Bool = { $0.hasPrefix("https://") && !$0.contains(" ") }
        guard let page = value(after: { $0.lowercased().contains("visit the following url")
                                        || $0.lowercased().contains("open the following url") }, where: isURL)
                ?? lines.first(where: isURL)
        else { return nil }
        let code = value(after: { $0.lowercased().hasPrefix("then enter the code") }, where: { !isURL($0) && !$0.contains(" ") })
        let filled = value(after: { $0.lowercased().contains("autofill the code") }, where: isURL)
        guard (code != nil && filled != nil) || complete else { return nil }
        return AwsSsoSignIn(session: session, verificationUri: page, verificationUriComplete: filled, userCode: code,
                            startedAt: startedAt, expiresAt: startedAt.addingTimeInterval(deviceCodeLifetime))
    }

    /// What the end of a device-code sign-in means: exit 0 wrote the
    /// token; past the code's time it ran out; anything else failed.
    public static func deviceLoginOutcome(exitCode: Int32, stderr: String, expiresAt: Date,
                                          now: Date = Date()) -> AwsSsoDeviceLogin.Outcome {
        if exitCode == 0 { return .signedIn }
        let lower = stderr.lowercased()
        if now >= expiresAt.addingTimeInterval(-5) || lower.contains("expired") { return .expired }
        let line = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty } ?? "aws sso login exited \(exitCode)"
        return .failed(String(line.prefix(300)))
    }
}
