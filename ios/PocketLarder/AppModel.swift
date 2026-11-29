import Foundation
import Observation
import PocketLarderKit

@MainActor @Observable
final class AppModel {
    enum SignInError: Error, Equatable {
        case invalidInvite, inviteExpired, inviteRedeemed, rateLimited, alreadySignedIn(name: String)
        case certificateRefused(host: String, reason: String?)
        /// Nothing was redeemed, because the invite's server is too old or too new for this app.
        case incompatible(Incompatibility, server: URL)
        /// Any other failed redeem.
        case failed(APIError, host: String)
        /// The Keychain refused the account, with the status it gave, if any.
        case keychainFailed(status: OSStatus?)
        /// A newer sign-in took over while this one waited.
        case overtaken
    }

    enum SignOutResult: Equatable {
        case done, unsentChanges(Int), failed(APIError)
    }

    var pendingInvite: Invite?
    /// Shown once on the welcome screen, then cleared.
    var signedOutLostChanges: Int?
    /// Set when an invite link opens while signed in. The root shows the message and clears it.
    var alreadySignedInAs: String?
    private(set) var account: Account?
    private(set) var larder: Larder?
    /// Set while the account's server is too old or too new for this app, and then the root shows only the blocking
    /// screen. In memory only, so every launch starts unblocked until its check.
    private(set) var incompatibility: Incompatibility?
    /// What the main screen shows. A different scope also sets `addTarget`, and assigning the same one changes nothing,
    /// so that re-checking it after a sync can't drop a target the user picked.
    var scope: Scope = .myView {
        didSet {
            guard scope != oldValue else { return }
            switch scope {
            case let .list(id): addTarget = id
            case .myView: addTarget = nil
            }
        }
    }
    /// The list new items go to. Nil means my list.
    var addTarget: String?
    /// True only on the demo's model.
    let isDemo: Bool
    /// On the app's own model, the demo's while it runs.
    private(set) var demo: AppModel?
    /// The demo's own new directory, which ending it deletes. Nil on every other model.
    let demoDirectory: URL?
    /// The model that started this demo.
    @ObservationIgnored private weak var demoOwner: AppModel?

    private let transport: any Transport
    private let files: LocalFiles
    /// False for the demo and the fixture, so that they can't read, replace or delete a real account.
    private let usesKeychain: Bool
    /// `Keychain.save`, except in a test that makes it fail.
    private let saveAccount: (Account) throws -> Void
    private var signInAttempts = 0
    /// So that only the latest version check decides.
    private var checks = 0
    private var enteredBackground: Date?

    /// The member's name, or the server's host until the first snapshot arrives.
    var memberName: String {
        guard let account else { return "" }
        return larder?.view?.member(account.memberId)?.name ?? account.server.host() ?? ""
    }

    /// For requests a screen sends itself, on the same transport as the sync. Nil when signed out.
    var client: APIClient? {
        account.map { APIClient(server: $0.server, token: $0.token, transport: transport) }
    }

    nonisolated static var defaultDataDirectory: URL {
        var directory = URL.applicationSupportDirectory.appending(path: "Larder")
        // `LocalFiles` never creates it, and iOS doesn't create Application Support itself.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        return directory
    }

    init(
        transport: any Transport = URLSessionTransport(),
        dataDirectory: URL = AppModel.defaultDataDirectory,
        saveAccount: @escaping (Account) throws -> Void = Keychain.save
    ) {
        self.transport = transport
        files = LocalFiles(directory: dataDirectory)
        usesKeychain = true
        self.saveAccount = saveAccount
        isDemo = false
        demoDirectory = nil
        account = Keychain.load()
        larder = account.map(makeLarder)
        #if DEBUG
        signedOutLostChanges = UserDefaults.standard.string(forKey: "signedOutLostChanges").flatMap { Int($0) }
        #endif
    }

    /// Signed in on the sample household, on a fake server and a new empty directory, so that nothing of a real account
    /// is touched. With an owner it is that model's demo, and otherwise the fixture. `server` makes the fake server from
    /// the household's snapshot.
    private init(household server: (Snapshot) -> any Transport, demoOf owner: AppModel?) {
        let url = Bundle.main.url(forResource: "household", withExtension: "json")!
        let snapshot = try! JSON.decoder.decode(Snapshot.self, from: Data(contentsOf: url))
        let directory = FileManager.default.temporaryDirectory.appending(path: newID())
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let account = Account(
            server: URL(string: "https://fixture.invalid")!,
            token: "fixture",
            memberId: snapshot.me.memberId,
            deviceId: snapshot.me.deviceId
        )
        transport = server(snapshot)
        files = LocalFiles(directory: directory)
        usesKeychain = false
        saveAccount = Keychain.save
        isDemo = owner != nil
        demoDirectory = owner == nil ? nil : directory
        demoOwner = owner
        self.account = account
        larder = makeLarder(account)
    }

    #if DEBUG
    /// The household of `-fixture`. Offline, the server can't be reached, so the first sync never succeeds. Outdated,
    /// the server is from before `GET /v1/version`.
    static func fixture(offline: Bool = false, outdated: Bool = false) -> AppModel {
        AppModel(
            household: { offline ? UnreachableTransport() as any Transport : FixtureTransport($0, outdated: outdated) },
            demoOf: nil
        )
    }
    #endif

    /// The welcome screen's way in without a server. It counts as a sign-in, so that a redeem still open can't sign
    /// this model in under the demo.
    func startDemo() {
        guard !isDemo, account == nil, demo == nil else { return }
        signInAttempts += 1
        demo = AppModel(household: { FixtureTransport($0) }, demoOf: self)
    }

    /// Ends the demo from its own model, and nothing of it stays.
    func leaveDemo() {
        guard isDemo else { return }
        wipe()
    }

    /// `init` reads no account while the phone is locked, so the root asks again on becoming active. The files stay,
    /// because they may hold unsent changes, and the root's version check does the first sync.
    func restoreFromKeychain() {
        guard usesKeychain, account == nil, let restored = Keychain.load() else { return }
        // So that an open redeem can't replace this account.
        signInAttempts += 1
        larder = makeLarder(restored)
        account = restored
        if pendingInvite != nil {
            pendingInvite = nil
            alreadySignedInAs = memberName
        }
    }

    /// The check of each activation and of Refresh. The larder sends no sync until there is an outcome, and none while the
    /// server is too old or too new. Couldn't check changes nothing, so a blocked app stays blocked. The outcome is nil
    /// when signed out.
    @discardableResult func checkServer() async -> ServerCompatibility? {
        guard let account, let larder else { return nil }
        checks += 1
        let check = checks
        larder.isHeld = true
        let outcome = await checkServer(at: account.server)
        // A newer check decides, and an answer for an account that signed out, or for another one, changes nothing.
        guard check == checks, self.larder === larder else { return outcome }
        switch outcome {
        case let .incompatible(incompatibility): self.incompatibility = incompatibility
        case .compatible: incompatibility = nil
        case .couldNotCheck: break
        }
        larder.isHeld = incompatibility != nil
        if !larder.isHeld { await larder.sync() }
        return outcome
    }

    /// Sends no token, so it also checks an invite's server before signing in.
    func checkServer(at server: URL) async -> ServerCompatibility {
        await APIClient(server: server, token: nil, transport: transport).serverVersion()
    }

    func didEnterBackground(now: Date = .now) {
        enteredBackground = now
    }

    /// More than five minutes away brings the main screen back to My view and my list.
    func didBecomeActive(now: Date = .now) {
        if let enteredBackground, now.timeIntervalSince(enteredBackground) > 300 {
            resetScope()
        }
        enteredBackground = nil
    }

    func open(_ url: URL) {
        guard let invite = parseInvite(url.absoluteString) else { return }
        if account == nil {
            pendingInvite = invite
        } else {
            alreadySignedInAs = memberName
        }
    }

    func signIn(_ invite: Invite, deviceName: String) async -> SignInError? {
        if account != nil { return .alreadySignedIn(name: memberName) }
        signInAttempts += 1
        let attempt = signInAttempts
        let outcome = await checkServer(at: invite.server)
        // A newer attempt or a restore took over during the check. Nothing is redeemed yet, so nothing needs signing out.
        guard attempt == signInAttempts else { return account == nil ? .overtaken : .alreadySignedIn(name: memberName) }
        if case let .incompatible(incompatibility) = outcome { return .incompatible(incompatibility, server: invite.server) }
        let redemption: Redemption
        do {
            redemption = try await APIClient(server: invite.server, token: nil, transport: transport)
                .redeem(code: invite.code, deviceName: deviceName)
        } catch {
            switch error {
            case .server(code: "invalid_invite"): return .invalidInvite
            case .server(code: "invite_expired"): return .inviteExpired
            case .server(code: "invite_redeemed"): return .inviteRedeemed
            case .server(code: "rate_limited"): return .rateLimited
            case let .certificateRefused(reason): return .certificateRefused(host: invite.server.host() ?? "", reason: reason)
            default: return .failed(error, host: invite.server.host() ?? "")
            }
        }
        // A newer attempt or a restore took over while this request was open. This answer must not replace that account
        // or sign the phone back in after it signed out, so the device it created is signed out.
        guard attempt == signInAttempts else {
            signOutQuietly(server: invite.server, token: redemption.token)
            return account == nil ? .overtaken : .alreadySignedIn(name: memberName)
        }
        let account = Account(server: invite.server, token: redemption.token, memberId: redemption.memberId, deviceId: redemption.deviceId)
        do {
            if usesKeychain { try saveAccount(account) }
        } catch {
            // Nothing holds the token now, so its device is signed out too.
            signOutQuietly(server: invite.server, token: redemption.token)
            return .keychainFailed(status: (error as? Keychain.SaveError)?.status)
        }
        // Files left by a failed wipe must never reach the new account.
        files.wipe()
        let larder = makeLarder(account)
        self.account = account
        self.larder = larder
        // A failed first sync leaves the phone signed in, and a 401 goes through `onSignedOut`.
        await larder.sync()
        return nil
    }

    func signOut(force: Bool) async -> SignOutResult {
        // The demo has no server to tell and nothing worth keeping.
        if isDemo {
            leaveDemo()
            return .done
        }
        guard let account, let larder else { return .done }
        if force {
            wipe()
            // So that no device row is left for an admin when the server can be reached.
            signOutQuietly(server: account.server, token: account.token)
            return .done
        }
        await larder.sync()
        // A 401 or a forced sign-out during the wait has wiped already, and a new account may have signed in since.
        guard self.larder === larder else { return .done }
        // A failed sync asks first: its question already says that everything on this iPhone goes.
        if let failure = larder.lastSyncFailure { return .failed(failure) }
        // Left only while the larder is held, because a sync that succeeds sends the whole queue.
        if !larder.pending.isEmpty { return .unsentChanges(larder.pending.count) }
        var failure: APIError?
        do {
            try await APIClient(server: account.server, token: account.token, transport: transport).signOut()
        } catch {
            failure = error
        }
        guard self.larder === larder else { return .done }
        // `unauthorized` means the server already treats this device as signed out.
        if let failure, failure != .server(code: "unauthorized") { return .failed(failure) }
        wipe()
        return .done
    }

    /// Deletes this member on the server, then everything on this iPhone as Sign out does. It sends no sync first, so
    /// unsent changes are lost, as the confirmation says. Nil when it worked, and when signed out.
    func deleteAccount() async -> APIError? {
        guard let account, let larder else { return nil }
        do {
            try await APIClient(server: account.server, token: account.token, transport: transport).deleteAccount()
        } catch {
            guard error == .server(code: "unauthorized") else { return error }
            // The server already treats this device as signed out, so the sync's 401 signs this iPhone out.
            await larder.sync()
            return nil
        }
        // A 401 or a forced sign-out during the wait has wiped already, and a new account may have signed in since.
        if self.larder === larder { wipe() }
        return nil
    }

    /// Signs the token's device out with one try, without waiting. A plain client can't reach `onSignedOut` and the task
    /// holds no `self`, so the answer can't touch this or a later account.
    private func signOutQuietly(server: URL, token: String) {
        let client = APIClient(server: server, token: token, transport: transport)
        Task { try? await client.signOut() }
    }

    private func makeLarder(_ account: Account) -> Larder {
        let larder = Larder(files: files, client: APIClient(server: account.server, token: account.token, transport: transport))
        larder.onSignedOut = { [weak self] lostChanges in
            self?.wipe()
            self?.signedOutLostChanges = lostChanges
        }
        return larder
    }

    /// One step on the main actor, so that nothing can be queued or written between the parts.
    private func wipe() {
        larder?.close()
        larder = nil
        account = nil
        incompatibility = nil
        resetScope()
        if usesKeychain { Keychain.delete() }
        files.wipe()
        // Any end of the demo, so that its model never shows a welcome screen of its own.
        if let demoDirectory {
            try? FileManager.default.removeItem(at: demoDirectory)
            if demoOwner?.demo === self { demoOwner?.demo = nil }
        }
    }

    private func resetScope() {
        scope = .myView
        addTarget = nil
    }
}
