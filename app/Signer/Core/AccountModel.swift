import Foundation
import Observation

/// Apple ID session state, saved credentials and the 2FA prompt handshake.
@MainActor
@Observable
final class AccountModel {
    enum State {
        case signedOut
        case signingIn
        case signedIn(AccountInfo)
    }

    private(set) var state: State = .signedOut
    private(set) var lastError: String?

    /// Set while Rust is waiting for the user to answer a 2FA prompt.
    private(set) var pendingPrompt: TwoFactorPrompt?
    @ObservationIgnored private var promptContinuation: CheckedContinuation<TwoFactorAction, Never>?

    var anisetteURL: String {
        didSet { UserDefaults.standard.set(anisetteURL, forKey: Self.anisetteKey) }
    }

    /// Server list, health checks and automatic fallback.
    @ObservationIgnored let anisette = AnisetteServers()

    @ObservationIgnored private let credentials = KeychainStore(service: "com.llamajose.signer.credentials")
    private static let anisetteKey = "anisetteURL"

    init() {
        anisetteURL = UserDefaults.standard.string(forKey: Self.anisetteKey) ?? defaultAnisetteUrl()
        // A server typed in before the list existed becomes a custom entry.
        if !anisette.servers.contains(where: { AnisetteServers.same($0.url, anisetteURL) }) {
            anisette.addCustom(anisetteURL)
        }
    }

    var isSigningIn: Bool {
        if case .signingIn = state { true } else { false }
    }

    var account: AccountInfo? {
        if case .signedIn(let info) = state { info } else { nil }
    }

    var savedEmail: String? { credentials.get(key: "email") }

    // MARK: Sign in / out

    func login(email: String, password: String, interactive: Bool = true) async {
        guard !isSigningIn else { return }
        state = .signingIn
        lastError = nil
        if anisette.autoFallback,
           let working = await anisette.workingServer(preferring: anisetteURL),
           !AnisetteServers.same(working, anisetteURL) {
            LogStore.shared.append(
                level: .warn, target: "app",
                message: "Anisette server \(anisette.name(for: anisetteURL)) isn't answering; switched to \(anisette.name(for: working))")
            anisetteURL = working
        }
        do {
            let info = try await Signer.signIn(
                email: email, password: password,
                anisetteUrl: anisetteURL, handler: TwoFactorBridge(model: self, interactive: interactive))
            credentials.set(key: "email", value: info.email)
            credentials.set(key: "password", value: password)
            state = .signedIn(info)
        } catch CoreError.Cancelled {
            state = .signedOut
        } catch let CoreError.Auth(message) {
            lastError = message
            state = .signedOut
        } catch {
            lastError = String(describing: error)
            state = .signedOut
        }
        dismissPrompt()
    }

    /// Signs back in with saved credentials. Normally no 2FA is needed because
    /// anisette state is reused; if Apple asks anyway, the sheet appears.
    func restoreSession(interactive: Bool = true) async {
        guard case .signedOut = state,
              let email = credentials.get(key: "email"),
              let password = credentials.get(key: "password") else { return }
        await login(email: email, password: password, interactive: interactive)
    }

    /// Waits for an in-flight sign-in (e.g. the one started at launch).
    func waitUntilSettled() async {
        while isSigningIn {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    func logout() async {
        await Signer.signOut()
        credentials.remove(key: "password") // keep the email to prefill the form
        lastError = nil
        state = .signedOut
    }

    // MARK: 2FA handshake

    fileprivate func presentPrompt(_ prompt: TwoFactorPrompt) async -> TwoFactorAction {
        promptContinuation?.resume(returning: .cancel) // never leave Rust hanging
        return await withCheckedContinuation { continuation in
            promptContinuation = continuation
            pendingPrompt = prompt
        }
    }

    func answerPrompt(_ action: TwoFactorAction) {
        let continuation = promptContinuation
        promptContinuation = nil
        pendingPrompt = nil
        continuation?.resume(returning: action)
    }

    private func dismissPrompt() {
        if promptContinuation != nil { answerPrompt(.cancel) }
        pendingPrompt = nil
    }
}

/// Called by Rust (off the main thread) when Apple wants a 2FA code.
private final class TwoFactorBridge: TwoFactorHandler, @unchecked Sendable {
    private let model: AccountModel
    private let interactive: Bool

    init(model: AccountModel, interactive: Bool) {
        self.model = model
        self.interactive = interactive
    }

    func requestCode(prompt: TwoFactorPrompt) async -> TwoFactorAction {
        // Background refresh can't show the 2FA sheet; give up instead of hanging.
        guard interactive else { return .cancel }
        return await model.presentPrompt(prompt)
    }
}
