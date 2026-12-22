import Foundation
import KanbanCodeCore
import KanbanCodeRemoteKit

/// The device-code sign-in to AWS IAM Identity Center on this Mac:
/// `aws sso login --use-device-code --no-browser` prints a page and a code
/// that any device can finish (the phone, when nobody is at the Mac), and
/// writes the token into `~/.aws/sso/cache` once someone does. One runs at
/// a time per SSO session; every approval that needs it joins it.
enum MacSsoDeviceLogin {
    static let start: AwsSsoDeviceLogin.Start = { profile, session in
        guard let aws = ShellCommand.findExecutable("aws") else { throw AwsSso.SsoError.noCli }
        let environment = ShellCommand.loginEnvironment.filter { !AwsSso.ignoredEnvironment.contains($0.key) }
        return try await Runs.shared.start(aws: aws, profile: profile, session: session, environment: environment)
    }

    private actor Runs {
        static let shared = Runs()

        private struct Run: Sendable {
            let prompt: AwsSsoSignIn
            let done: Task<AwsSsoDeviceLogin.Outcome, Never>
        }

        /// By `AwsSso.signInKey`, until the CLI exits.
        private var runs: [String: Task<Run, Error>] = [:]

        func start(aws: String, profile: String, session: String?,
                   environment: [String: String]) async throws -> AwsSsoDeviceLogin {
            let key = AwsSso.signInKey(profile: profile, session: session)
            if let existing = runs[key], let run = try? await existing.value, run.prompt.isWaiting() {
                return Self.login(run)
            }
            let arguments = AwsSso.deviceLoginArguments(profile: profile, session: session)
            let starting = Task<Run, Error> {
                KanbanCodeLog.info("vault", "AWS SSO sign-in expired, starting the device-code login (aws \(arguments.joined(separator: " ")))")
                let process = try DeviceLoginProcess.launch(aws: aws, arguments: arguments, environment: environment)
                let prompt: AwsSsoSignIn
                do {
                    prompt = try await process.prompt(session: key, startedAt: Date())
                } catch {
                    process.terminate()
                    throw error
                }
                let done = Task { await process.wait(expiresAt: prompt.expiresAt) }
                return Run(prompt: prompt, done: done)
            }
            runs[key] = starting
            let run: Run
            do {
                run = try await starting.value
            } catch {
                if runs[key] == starting { runs[key] = nil }
                throw error
            }
            Task {
                let outcome = await run.done.value
                KanbanCodeLog.info("vault", "AWS device-code login for \(key) ended: \(outcome)")
                self.ended(key, starting)
            }
            return Self.login(run)
        }

        private func ended(_ key: String, _ task: Task<Run, Error>) {
            if runs[key] == task { runs[key] = nil }
        }

        private static func login(_ run: Run) -> AwsSsoDeviceLogin {
            AwsSsoDeviceLogin(prompt: run.prompt, finished: { await run.done.value })
        }
    }
}

/// One `aws sso login --use-device-code` process: what it printed so far
/// and how it ended. Its pipe and exit callbacks run on background queues,
/// so nothing here is tied to an actor.
private final class DeviceLoginProcess: @unchecked Sendable {
    private let process = Process()
    private let outPipe = Pipe()
    private let errPipe = Pipe()
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()
    private var exitCode: Int32?

    /// How long the CLI may take to print the page and the code.
    static let promptTimeout: TimeInterval = 30

    static func launch(aws: String, arguments: [String], environment: [String: String]) throws -> DeviceLoginProcess {
        let run = DeviceLoginProcess()
        run.process.executableURL = URL(fileURLWithPath: aws)
        run.process.arguments = arguments
        run.process.environment = environment
        run.process.standardInput = FileHandle.nullDevice
        run.process.standardOutput = run.outPipe
        run.process.standardError = run.errPipe
        run.outPipe.fileHandleForReading.readabilityHandler = { [weak run] handle in
            let data = handle.availableData
            run?.append(data, toErr: false)
        }
        run.errPipe.fileHandleForReading.readabilityHandler = { [weak run] handle in
            let data = handle.availableData
            run?.append(data, toErr: true)
        }
        run.process.terminationHandler = { [weak run] process in
            run?.exited(process.terminationStatus)
        }
        try run.process.run()
        return run
    }

    private func append(_ data: Data, toErr: Bool) {
        guard !data.isEmpty else { return }
        lock.withLock {
            if toErr { err.append(data) } else { out.append(data) }
        }
    }

    private func exited(_ status: Int32) {
        lock.withLock { exitCode = status }
    }

    private var snapshot: (out: String, err: String, exitCode: Int32?) {
        lock.withLock { (String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self), exitCode) }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    /// The page and the code, once printed.
    func prompt(session: String, startedAt: Date) async throws -> AwsSsoSignIn {
        let deadline = Date().addingTimeInterval(Self.promptTimeout)
        while true {
            let now = snapshot
            let stopped = now.exitCode != nil || Date() >= deadline
            if let signIn = AwsSso.deviceSignIn(output: now.out, session: session, startedAt: startedAt, complete: stopped) {
                return signIn
            }
            if stopped {
                let line = (now.err + "\n" + now.out).split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
                throw AwsSso.SsoError.failed("aws sso login --use-device-code printed no sign-in page\(line.map { ": \($0)" } ?? "")")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Waits for the CLI to end; one still running well past the code's
    /// time is stopped.
    func wait(expiresAt: Date) async -> AwsSsoDeviceLogin.Outcome {
        while snapshot.exitCode == nil {
            if Date() > expiresAt.addingTimeInterval(30) { terminate() }
            try? await Task.sleep(for: .seconds(1))
        }
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        let rest = (try? errPipe.fileHandleForReading.readToEnd()) ?? nil
        if let rest { append(rest, toErr: true) }
        let end = snapshot
        return AwsSso.deviceLoginOutcome(exitCode: end.exitCode ?? 1, stderr: end.err, expiresAt: expiresAt)
    }
}
