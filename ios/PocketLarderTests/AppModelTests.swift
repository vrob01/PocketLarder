import Foundation
import PocketLarderKit
import Security
import Testing
@testable import PocketLarder

private let example = "pocketlarder://invite?server=https%3A%2F%2Flists.example.com&code=fdd4efb3-cf5b-44e7-bec4-94df8e478f5f.ArBLMeKiOpJu5jbcasIRDr8-zlqlbdWCoIfZ9EsLPio"
private let server = URL(string: "https://lists.example.test")!
private let invite = Invite(server: server, code: "code")
private let member = "10000000-0000-4000-8000-000000000001"
private let device = "10000000-0000-4000-8000-0000000000d1"
private let account = Account(server: server, token: "test-token", memberId: member, deviceId: device)
private let offline = FakeTransport.Step.error(URLError(.notConnectedToInternet))
private let unauthorized = FakeTransport.Step.answer(status: 401, json: #"{"error":"unauthorized"}"#)
private let signedOut = FakeTransport.Step.answer(status: 204, json: "")
private let compatibleJSON = #"{"version":"\#(minimumServerVersion)"}"#
/// The minimum, so that raising it changes nothing here.
private let compatible = FakeTransport.Step.answer(status: 200, json: compatibleJSON)
/// What a server from before `GET /v1/version` answers.
private let oldServer = FakeTransport.Step.answer(status: 404, json: "404 page not found\n")
/// Below any minimum the setting can have.
private let tooOld = FakeTransport.Step.answer(status: 200, json: #"{"version":"0.0.0"}"#)
private let tooNew = FakeTransport.Step.answer(status: 200, json: #"{"version":"\#(supportedServerMajor + 1).0.0"}"#)

private func redeemJSON(token: String) -> String {
    #"{"token":"\#(token)","member_id":"\#(member)","device_id":"\#(device)"}"#
}

private func redeemed(token: String = "test-token") -> FakeTransport.Step {
    .answer(status: 200, json: redeemJSON(token: token))
}

private let syncJSON = #"""
    {"rejected":[],"snapshot":{"me":{"member_id":"\#(member)","device_id":"\#(device)","is_admin":true},\#
    "members":[{"id":"\#(member)","name":"Alex","is_admin":true,"privacy":"open"}],\#
    "lists":[],"stores":[],"categories":[],"items":[],"placements":[],"entries":[]}}
    """#
private let synced = FakeTransport.Step.answer(status: 200, json: syncJSON)

private func tea() -> Op {
    Op(.entryAdd, id: newID(), listId: newID(), text: "Tea")
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: newID())
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func contents(_ directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path)
}

/// A new directory holding what a signed-in phone leaves behind: a snapshot and 1 unsent op.
private func seededDirectory() throws -> URL {
    let directory = try temporaryDirectory()
    let files = LocalFiles(directory: directory)
    try files.save(snapshot: try JSON.decoder.decode(SyncResponse.self, from: Data(syncJSON.utf8)).snapshot)
    try files.save(queue: [PendingOp(op: tea(), at: .now)])
    return directory
}

/// Signed in with a new directory and an empty Keychain. `script` answers the requests after the sign-in's three: the
/// version check, the redeem and the first sync.
@MainActor private func signedIn(
    _ script: [FakeTransport.Step] = []
) async throws -> (model: AppModel, transport: FakeTransport, directory: URL) {
    Keychain.delete()
    let directory = try temporaryDirectory()
    let transport = FakeTransport([compatible, redeemed(), synced] + script)
    let model = AppModel(transport: transport, dataDirectory: directory)
    try #require(await model.signIn(invite, deviceName: "iPhone") == nil)
    return (model, transport, directory)
}

private func paths(_ transport: FakeTransport) async -> [String?] {
    await transport.requests.map(\.url?.path)
}

/// A forced sign-out returns before its request reaches the transport.
@MainActor private func revokeShows(_ transport: FakeTransport) async -> Bool {
    await waitUntil { await paths(transport).contains("/v1/signout") }
}

/// Every request sent with `token`, as its method, host and path.
private func sent(_ transport: FakeTransport, token: String) async -> [String] {
    await transport.requests
        .filter { $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)" }
        .map { "\($0.httpMethod ?? "") \($0.url?.host() ?? "")\($0.url?.path ?? "")" }
}

/// A `sync()` the test doesn't wait for. It runs up to its first suspension before the initializer returns.
@MainActor private final class SyncCall {
    private(set) var returned = false

    init(_ larder: Larder) {
        Task.immediate {
            await larder.sync()
            self.returned = true
        }
    }
}

/// False after 30 seconds, so a bug fails the test instead of hanging the gate.
@MainActor private func waitUntil(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<3000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// A `signIn` the test doesn't wait for yet, whose redeem is open on the script's second step, a `.hold`, after the
/// version check on the first.
@MainActor private func openSignIn(_ model: AppModel, _ transport: FakeTransport) async throws -> Task<AppModel.SignInError?, Never> {
    let redeeming = Task { await model.signIn(invite, deviceName: "iPhone") }
    try #require(await waitUntil { await transport.requests.count == 2 })
    return redeeming
}

/// A sign-in still waiting for its answer, overtaken by a second one that completed, with an empty Keychain before.
/// `script` answers the requests after those five, two of them version checks. By default `signedOut` answers the late answer's revoke and a
/// forced sign-out, and the last step answers a request a correct run never sends, such as the sync that a late answer
/// must not start, so a bug fails the test instead of crashing the process.
@MainActor private func overtakenSignIn(_ script: [FakeTransport.Step] = [signedOut, signedOut, synced]) async throws -> (
    model: AppModel, transport: FakeTransport, directory: URL, first: Task<AppModel.SignInError?, Never>
) {
    Keychain.delete()
    let directory = try temporaryDirectory()
    let transport = FakeTransport([compatible, .hold, compatible, redeemed(token: "next-token"), synced] + script)
    let model = AppModel(transport: transport, dataDirectory: directory)
    let first = try await openSignIn(model, transport)
    try #require(await model.signIn(invite, deviceName: "iPhone") == nil)
    return (model, transport, directory, first)
}

private struct RedeemBody: Decodable {
    let code, deviceName: String
}

private struct SyncBody: Decodable {
    let ops: [Op]
}

private struct SaveFailed: Error {}

extension KeychainSuite {
    @Test @MainActor func openingInviteLinkSetsPendingInvite() throws {
        defer { Keychain.delete() }
        let model = AppModel(transport: FakeTransport([]), dataDirectory: try temporaryDirectory())
        model.open(try #require(URL(string: example)))
        let invite = try #require(parseInvite(example))
        #expect(model.pendingInvite == invite)

        model.open(try #require(URL(string: "https://example.com")))
        #expect(model.pendingInvite == invite)
    }

    @Test @MainActor func signInStoresAccountAndSyncs() async throws {
        defer { Keychain.delete() }
        let transport = FakeTransport([compatible, redeemed(), synced])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())
        #expect(model.memberName == "")

        #expect(await model.signIn(invite, deviceName: "Kitchen iPhone") == nil)

        #expect(model.account == account)
        #expect(Keychain.load() == model.account)
        #expect(model.larder?.snapshot != nil)
        #expect(model.memberName == "Alex")
        let requests = await transport.requests
        #expect(requests.map(\.url?.path) == ["/v1/version", "/v1/invites/redeem", "/v1/sync"])
        let body = try JSON.decoder.decode(RedeemBody.self, from: try #require(requests.first { $0.url?.path == "/v1/invites/redeem" }?.httpBody))
        #expect(body.deviceName == "Kitchen iPhone")
        #expect(body.code == "code")
    }

    @Test @MainActor func signInErrors() async throws {
        defer { Keychain.delete() }
        let cases: [(FakeTransport.Step, AppModel.SignInError)] = [
            (.answer(status: 401, json: #"{"error":"invalid_invite"}"#), .invalidInvite),
            (.answer(status: 410, json: #"{"error":"invite_expired"}"#), .inviteExpired),
            (.answer(status: 409, json: #"{"error":"invite_redeemed"}"#), .inviteRedeemed),
            (.answer(status: 429, json: #"{"error":"rate_limited"}"#), .rateLimited),
            (.error(CertificateRefused(reason: "R")), .certificateRefused(host: "lists.example.test", reason: "R")),
            (.error(URLError(.serverCertificateUntrusted)), .certificateRefused(host: "lists.example.test", reason: nil)),
            (.error(URLError(.cannotFindHost)), .failed(.offline(.hostNotFound), host: "lists.example.test")),
            (.error(URLError(.cannotConnectToHost)), .failed(.offline(.refused), host: "lists.example.test")),
            (.error(URLError(.timedOut)), .failed(.offline(.timedOut), host: "lists.example.test")),
            (offline, .failed(.offline(.noNetwork), host: "lists.example.test")),
            (.error(URLError(.networkConnectionLost)), .failed(.offline(.connectionLost), host: "lists.example.test")),
            (.error(URLError(.secureConnectionFailed)), .failed(.offline(.tlsFailed), host: "lists.example.test")),
            (.error(URLError(.badServerResponse)), .failed(.offline(.other(code: -1011)), host: "lists.example.test")),
            (.answer(status: 500, json: #"{"error":"internal"}"#), .failed(.server(code: "internal"), host: "lists.example.test")),
            (.answer(status: 502, json: "Bad Gateway"), .failed(.unexpected(status: 502), host: "lists.example.test")),
            (.answer(status: 301, json: ""), .failed(.unexpected(status: 301), host: "lists.example.test")),
            (.answer(status: 200, json: "<html>Sign in to the Wi-Fi</html>"), .failed(.notPocketLarder(status: 200), host: "lists.example.test")),
        ]
        for (step, expected) in cases {
            let model = AppModel(transport: FakeTransport([compatible, step]), dataDirectory: try temporaryDirectory())
            #expect(await model.signIn(invite, deviceName: "iPhone") == expected)
            #expect(model.account == nil)
            #expect(model.larder == nil)
            #expect(Keychain.load() == nil)
        }
    }

    @Test @MainActor func unauthorizedSyncSignsOut() async throws {
        defer { Keychain.delete() }
        let (model, _, directory) = try await signedIn([unauthorized])
        let larder = try #require(model.larder)
        try larder.perform([tea(), tea()])

        await larder.sync()

        #expect(model.account == nil)
        #expect(model.larder == nil)
        #expect(Keychain.load() == nil)
        #expect(try contents(directory) == [])
        #expect(model.signedOutLostChanges == 2)
    }

    @Test @MainActor func signOutPaths() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn([offline, signedOut])
        let op = tea()
        try model.larder?.perform([op])

        #expect(await model.signOut(force: false) == .failed(.offline(.noNetwork)))
        #expect(model.account == account)
        #expect(Keychain.load() == account)
        #expect(model.larder?.pending.map(\.op) == [op])
        #expect(!(await paths(transport)).contains("/v1/signout"))

        #expect(await model.signOut(force: true) == .done)
        #expect(model.account == nil)
        #expect(model.larder == nil)
        #expect(Keychain.load() == nil)
        #expect(try contents(directory) == [])
        #expect(model.signedOutLostChanges == nil)
        #expect(await revokeShows(transport))

        let (clean, cleanTransport, cleanDirectory) = try await signedIn([synced, signedOut])
        #expect(await clean.signOut(force: false) == .done)
        let last = try #require(await cleanTransport.requests.last)
        #expect(last.httpMethod == "POST")
        #expect(last.url?.path == "/v1/signout")
        #expect(clean.account == nil)
        #expect(Keychain.load() == nil)
        #expect(try contents(cleanDirectory) == [])
        #expect(clean.signedOutLostChanges == nil)
    }

    @Test @MainActor func inviteLinkWhileSignedIn() async throws {
        defer { Keychain.delete() }
        let (model, transport, _) = try await signedIn()

        model.open(try #require(URL(string: example)))
        #expect(model.alreadySignedInAs == "Alex")
        #expect(model.pendingInvite == nil)
        #expect(model.account == account)

        #expect(await model.signIn(invite, deviceName: "iPhone") == .alreadySignedIn(name: "Alex"))
        #expect(model.account == account)
        #expect(await transport.requests.count == 3)
    }

    @Test @MainActor func forcedSignOutDropsAnswerInFlight() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn([.hold, signedOut])
        let call = SyncCall(try #require(model.larder))
        try #require(await waitUntil { await transport.requests.count == 4 })

        #expect(await model.signOut(force: true) == .done)
        #expect(!call.returned)
        #expect(await waitUntil { await transport.requests.count == 5 })

        await transport.release(status: 200, json: syncJSON)
        try #require(await waitUntil { call.returned })
        #expect(try contents(directory) == [])
        #expect(model.account == nil)
        #expect(await transport.requests.count == 5)
    }

    @Test @MainActor func lateUnauthorizedSparesNextAccount() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn([.hold, signedOut, compatible, redeemed(token: "next-token"), synced])
        let call = SyncCall(try #require(model.larder))
        try #require(await waitUntil { await transport.requests.count == 4 })

        #expect(await model.signOut(force: true) == .done)
        #expect(await waitUntil { await transport.requests.count == 5 })
        #expect(await model.signIn(invite, deviceName: "iPhone") == nil)
        let next = try #require(model.account)
        #expect(next.token == "next-token")

        await transport.release(status: 401, json: #"{"error":"unauthorized"}"#)
        try #require(await waitUntil { call.returned })
        #expect(model.account == next)
        #expect(Keychain.load() == next)
        #expect(model.larder?.snapshot != nil)
        #expect(try contents(directory).contains("snapshot.json"))
        #expect(model.signedOutLostChanges == nil)
    }

    @Test @MainActor func lateRedeemSparesSignedInAccount() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory, first) = try await overtakenSignIn()
        let next = try #require(model.account)
        let larder = try #require(model.larder)
        #expect(next.token == "next-token")

        await transport.release(status: 200, json: redeemJSON(token: "late-token"))

        #expect(await first.value == .alreadySignedIn(name: "Alex"))
        #expect(model.account == next)
        #expect(Keychain.load() == next)
        #expect(model.larder === larder)
        #expect(try contents(directory).contains("snapshot.json"))
        #expect(await revokeShows(transport))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.count == 6)
        #expect(await sent(transport, token: "late-token") == ["POST lists.example.test/v1/signout"])
    }

    @Test @MainActor func lateRedeemIgnoresRevokeAnswer() async throws {
        defer { Keychain.delete() }
        for answer in [unauthorized, .answer(status: 500, json: #"{"error":"internal"}"#), offline] {
            let (model, transport, directory, first) = try await overtakenSignIn([answer, synced])
            let next = try #require(model.account)
            let larder = try #require(model.larder)

            await transport.release(status: 200, json: redeemJSON(token: "late-token"))

            #expect(await first.value == .alreadySignedIn(name: "Alex"))
            #expect(await revokeShows(transport))
            try await Task.sleep(for: .milliseconds(50))
            #expect(model.account == next)
            #expect(Keychain.load() == next)
            #expect(model.larder === larder)
            #expect(try contents(directory).contains("snapshot.json"))
            #expect(model.signedOutLostChanges == nil)
            #expect(await transport.requests.count == 6)
        }
    }

    @Test @MainActor func heldLateRevokeSparesSignedInAccount() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory, first) = try await overtakenSignIn([.hold, synced])
        let next = try #require(model.account)
        let larder = try #require(model.larder)
        await transport.release(status: 200, json: redeemJSON(token: "late-token"))

        var dropped: AppModel.SignInError?
        Task { dropped = await first.value }
        #expect(await waitUntil { dropped != nil })
        #expect(dropped == .alreadySignedIn(name: "Alex"))
        try #require(await revokeShows(transport))

        await transport.release(status: 401, json: #"{"error":"unauthorized"}"#)

        try await Task.sleep(for: .milliseconds(50))
        #expect(model.account == next)
        #expect(Keychain.load() == next)
        #expect(model.larder === larder)
        #expect(try contents(directory).contains("snapshot.json"))
        #expect(model.signedOutLostChanges == nil)
        #expect(await transport.requests.count == 6)
    }

    @Test @MainActor func lateRedeemAfterSignOutStaysSignedOut() async throws {
        defer { Keychain.delete() }
        let (model, transport, _, first) = try await overtakenSignIn()
        #expect(await model.signOut(force: true) == .done)
        #expect(await revokeShows(transport))
        #expect(await transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer next-token")

        await transport.release(status: 200, json: redeemJSON(token: "late-token"))

        #expect(await first.value == .overtaken)
        #expect(model.account == nil)
        #expect(model.larder == nil)
        #expect(Keychain.load() == nil)
        #expect(await waitUntil { await transport.requests.count == 7 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.count == 7)
        #expect(await sent(transport, token: "late-token") == ["POST lists.example.test/v1/signout"])
    }

    @Test @MainActor func forcedSignOutRevokesDevice() async throws {
        defer { Keychain.delete() }
        let invalid = FakeTransport.Step.answer(status: 400, json: #"{"error":"invalid"}"#)
        let routes: [(script: [FakeTransport.Step], dialog: AppModel.SignOutResult?)] = [
            ([signedOut], nil),
            ([invalid, signedOut], .failed(.server(code: "invalid"))),
            ([offline, signedOut], .failed(.offline(.noNetwork))),
        ]
        for route in routes {
            let (model, transport, directory) = try await signedIn(route.script)
            if let dialog = route.dialog {
                try model.larder?.perform([tea()])
                #expect(await model.signOut(force: false) == dialog)
            }
            #expect(!(await paths(transport)).contains("/v1/signout"))

            #expect(await model.signOut(force: true) == .done)

            #expect(model.account == nil)
            #expect(model.larder == nil)
            #expect(Keychain.load() == nil)
            #expect(try contents(directory) == [])
            #expect(model.signedOutLostChanges == nil)
            #expect(await revokeShows(transport))
            if route.dialog == nil {
                #expect(await model.signOut(force: true) == .done)
            }
            try await Task.sleep(for: .milliseconds(50))
            let revokes = await transport.requests.filter { $0.url?.path == "/v1/signout" }
            #expect(revokes.count == 1)
            #expect(revokes.first?.httpMethod == "POST")
            #expect(revokes.first?.url?.host() == "lists.example.test")
            #expect(revokes.first?.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        }
    }

    @Test @MainActor func forcedSignOutIgnoresRevokeAnswer() async throws {
        defer { Keychain.delete() }
        for answer in [unauthorized, .answer(status: 500, json: #"{"error":"internal"}"#), offline] {
            let (model, transport, directory) = try await signedIn([answer])

            #expect(await model.signOut(force: true) == .done)

            #expect(await revokeShows(transport))
            try await Task.sleep(for: .milliseconds(50))
            #expect(model.account == nil)
            #expect(model.larder == nil)
            #expect(Keychain.load() == nil)
            #expect(try contents(directory) == [])
            #expect(model.signedOutLostChanges == nil)
            #expect(await transport.requests.count == 4)
        }
    }

    @Test @MainActor func heldRevokeSparesNextAccount() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn([.hold, compatible, redeemed(token: "next-token"), synced])
        var returned = false
        Task {
            _ = await model.signOut(force: true)
            returned = true
        }
        #expect(await waitUntil { returned })
        // If it never shows, the next `signIn` would wait on the `.hold` itself, and nothing is held to release.
        try #require(await revokeShows(transport))
        #expect(await model.signIn(invite, deviceName: "iPhone") == nil)

        await transport.release(status: 401, json: #"{"error":"unauthorized"}"#)

        try await Task.sleep(for: .milliseconds(50))
        #expect(model.account?.token == "next-token")
        #expect(Keychain.load() == model.account)
        #expect(try contents(directory).contains("snapshot.json"))
        #expect(model.signedOutLostChanges == nil)
        #expect(await transport.requests.count == 7)
    }

    @Test @MainActor func failedSaveRevokesDevice() async throws {
        defer { Keychain.delete() }
        for answer in [unauthorized, .answer(status: 500, json: #"{"error":"internal"}"#), offline] {
            let directory = try seededDirectory()
            let transport = FakeTransport([compatible, redeemed(), answer, synced])
            let model = AppModel(transport: transport, dataDirectory: directory, saveAccount: { _ in throw SaveFailed() })

            #expect(await model.signIn(invite, deviceName: "iPhone") == .keychainFailed(status: nil))

            #expect(await revokeShows(transport))
            try await Task.sleep(for: .milliseconds(50))
            #expect(await sent(transport, token: "test-token") == ["POST lists.example.test/v1/signout"])
            #expect(model.account == nil)
            #expect(model.larder == nil)
            #expect(Keychain.load() == nil)
            #expect(try contents(directory).sorted() == ["queue.json", "snapshot.json"])
            #expect(model.signedOutLostChanges == nil)
            #expect(await transport.requests.count == 3)
        }
    }

    @Test @MainActor func failedSaveNamesItsStatus() async throws {
        defer { Keychain.delete() }
        let transport = FakeTransport([compatible, redeemed(), signedOut])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory(), saveAccount: { _ in
            throw Keychain.SaveError(status: errSecInteractionNotAllowed)
        })

        #expect(await model.signIn(invite, deviceName: "iPhone") == .keychainFailed(status: errSecInteractionNotAllowed))

        #expect(model.account == nil)
        #expect(await revokeShows(transport))
    }

    @Test @MainActor func heldFailedSaveRevokeSparesNextAccount() async throws {
        defer { Keychain.delete() }
        let directory = try temporaryDirectory()
        let transport = FakeTransport([compatible, redeemed(), .hold, compatible, redeemed(token: "next-token"), synced, synced])
        var failsOnce = true
        let model = AppModel(transport: transport, dataDirectory: directory, saveAccount: {
            if failsOnce {
                failsOnce = false
                throw SaveFailed()
            }
            try Keychain.save($0)
        })
        var dropped: AppModel.SignInError?
        Task { dropped = await model.signIn(invite, deviceName: "iPhone") }
        #expect(await waitUntil { dropped != nil })
        #expect(dropped == .keychainFailed(status: nil))
        // If it never shows, the next `signIn` would wait on the `.hold` itself, and nothing is held to release.
        try #require(await revokeShows(transport))
        #expect(await model.signIn(invite, deviceName: "iPhone") == nil)
        let next = try #require(model.account)
        let larder = try #require(model.larder)
        #expect(next.token == "next-token")

        await transport.release(status: 401, json: #"{"error":"unauthorized"}"#)

        try await Task.sleep(for: .milliseconds(50))
        #expect(model.account == next)
        #expect(Keychain.load() == next)
        #expect(model.larder === larder)
        #expect(try contents(directory).contains("snapshot.json"))
        #expect(model.signedOutLostChanges == nil)
        #expect(await transport.requests.count == 6)
        #expect(await sent(transport, token: "test-token") == ["POST lists.example.test/v1/signout"])
    }

    @Test @MainActor func signInIgnoresLeftoverFiles() async throws {
        defer { Keychain.delete() }
        let transport = FakeTransport([compatible, redeemed(), synced])
        let model = AppModel(transport: transport, dataDirectory: try seededDirectory())

        try #require(await model.signIn(invite, deviceName: "iPhone") == nil)

        let request = try #require(await transport.requests.last)
        let body = try JSON.decoder.decode(SyncBody.self, from: try #require(request.httpBody))
        #expect(body.ops.isEmpty)
        #expect(model.larder?.pending.isEmpty == true)
    }

    @Test @MainActor func relaunchRestoresAccount() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn()

        let relaunched = AppModel(transport: transport, dataDirectory: directory)

        #expect(relaunched.account == model.account)
        #expect(relaunched.larder?.view != nil)
        #expect(relaunched.larder?.view == model.larder?.view)
        #expect(relaunched.memberName == "Alex")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.count == 3)
    }

    /// A failed sync asks first and sends no sign-out request, even with unsent changes: its question already says that
    /// everything on this iPhone goes.
    @Test @MainActor func signOutAfterFailedSync() async throws {
        defer { Keychain.delete() }
        let cases: [(FakeTransport.Step, APIError)] = [
            (offline, .offline(.noNetwork)),
            (.answer(status: 400, json: #"{"error":"invalid"}"#), .server(code: "invalid")),
            (.answer(status: 301, json: ""), .unexpected(status: 301)),
            (.answer(status: 502, json: "Bad Gateway"), .unexpected(status: 502)),
            (.answer(status: 429, json: #"{"error":"rate_limited"}"#), .server(code: "rate_limited")),
            (.error(CertificateRefused(reason: "R")), .certificateRefused(reason: "R")),
        ]
        for (answer, failure) in cases {
            let (model, transport, directory) = try await signedIn([answer])
            let op = tea()
            try model.larder?.perform([op])

            #expect(await model.signOut(force: false) == .failed(failure))

            #expect(model.account == account)
            #expect(Keychain.load() == account)
            #expect(model.larder?.pending.map(\.op) == [op])
            #expect(LocalFiles(directory: directory).load().queue.map(\.op) == [op])
            #expect(!(await paths(transport)).contains("/v1/signout"))
        }

        // A 401 during the sync has wiped already.
        let revoked = try await signedIn([unauthorized])
        try revoked.model.larder?.perform([tea()])
        #expect(await revoked.model.signOut(force: false) == .done)
        #expect(revoked.model.account == nil)
        #expect(Keychain.load() == nil)
        #expect(revoked.model.signedOutLostChanges == 1)
        #expect(!(await paths(revoked.transport)).contains("/v1/signout"))
    }

    /// Only `unauthorized` and a success sign out: then the server already treats this device as signed out.
    @Test @MainActor func signOutRequestAnswers() async throws {
        defer { Keychain.delete() }
        let cases: [(FakeTransport.Step, AppModel.SignOutResult)] = [
            (.answer(status: 403, json: "Forbidden"), .failed(.unexpected(status: 403))),
            (.answer(status: 500, json: #"{"error":"internal"}"#), .failed(.server(code: "internal"))),
            (.answer(status: 502, json: "Bad Gateway"), .failed(.unexpected(status: 502))),
            (offline, .failed(.offline(.noNetwork))),
            (.answer(status: 429, json: #"{"error":"rate_limited"}"#), .failed(.server(code: "rate_limited"))),
            (.error(URLError(.serverCertificateUntrusted)), .failed(.certificateRefused(reason: nil))),
            (unauthorized, .done),
            (signedOut, .done),
        ]
        for (answer, result) in cases {
            let (model, transport, directory) = try await signedIn([synced, answer])

            #expect(await model.signOut(force: false) == result)

            #expect(await transport.requests.last?.url?.path == "/v1/signout")
            if result == .done {
                #expect(model.account == nil)
                #expect(Keychain.load() == nil)
                #expect(try contents(directory) == [])
                #expect(model.signedOutLostChanges == nil)
            } else {
                #expect(model.account == account)
                #expect(Keychain.load() == account)
                #expect(try contents(directory).contains("snapshot.json"))
            }
        }
    }

    /// Changes stay unsent after a sync without a failure only while the larder is held.
    @Test @MainActor func heldSignOutAsksAboutUnsentChanges() async throws {
        defer { Keychain.delete() }
        let (model, transport, _) = try await signedIn()
        let larder = try #require(model.larder)
        larder.isHeld = true
        try larder.perform([tea()])

        #expect(await model.signOut(force: false) == .unsentChanges(1))

        #expect(model.account == account)
        #expect(Keychain.load() == account)
        #expect(larder.pending.count == 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await paths(transport) == ["/v1/version", "/v1/invites/redeem", "/v1/sync"])
    }

    /// Without a sync first, so the unsent change is lost, and with no signed-out message.
    @Test @MainActor func deleteAccountWipes() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn([signedOut])
        try model.larder?.perform([tea()])

        #expect(await model.deleteAccount() == nil)

        #expect(await paths(transport) == ["/v1/version", "/v1/invites/redeem", "/v1/sync", "/v1/account"])
        let last = try #require(await transport.requests.last)
        #expect(last.httpMethod == "DELETE")
        #expect(last.httpBody == nil)
        #expect(last.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        #expect(model.account == nil)
        #expect(model.larder == nil)
        #expect(Keychain.load() == nil)
        #expect(try contents(directory) == [])
        #expect(model.signedOutLostChanges == nil)
        #expect(await model.deleteAccount() == nil)
        #expect(await transport.requests.count == 4)
    }

    @Test @MainActor func deleteAccountRefusedKeepsEverything() async throws {
        defer { Keychain.delete() }
        let (model, _, directory) = try await signedIn([.answer(status: 409, json: #"{"error":"last_admin"}"#)])
        let op = tea()
        try model.larder?.perform([op])

        #expect(await model.deleteAccount() == .server(code: "last_admin"))

        #expect(model.account == account)
        #expect(Keychain.load() == account)
        #expect(model.larder?.pending.map(\.op) == [op])
        #expect(try contents(directory).sorted() == ["queue.json", "snapshot.json"])
    }

    /// `unauthorized` means the server already treats this device as signed out, so the sync's 401 signs it out.
    @Test @MainActor func deleteAccountUnauthorizedSignsOut() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn([unauthorized, unauthorized])

        #expect(await model.deleteAccount() == nil)

        #expect(await paths(transport) == ["/v1/version", "/v1/invites/redeem", "/v1/sync", "/v1/account", "/v1/sync"])
        #expect(model.account == nil)
        #expect(model.larder == nil)
        #expect(Keychain.load() == nil)
        #expect(try contents(directory) == [])
        #expect(model.signedOutLostChanges == 0)
    }

    // A model built with an empty Keychain stands in for a locked launch, because `load()` returns nil in both cases
    // and a test can't lock the simulator. `Keychain.save` after `init` stands in for the phone unlocking.

    @Test @MainActor func activeRestoresLockedLaunch() async throws {
        defer { Keychain.delete() }
        let directory = try seededDirectory()
        let transport = FakeTransport([unauthorized])
        let model = AppModel(transport: transport, dataDirectory: directory)
        #expect(model.account == nil)
        #expect(model.larder == nil)
        #expect(try contents(directory).sorted() == ["queue.json", "snapshot.json"])

        try Keychain.save(account)
        model.restoreFromKeychain()

        #expect(model.account == account)
        #expect(model.memberName == "Alex")
        #expect(model.larder?.pending.count == 1)
        #expect(try contents(directory).sorted() == ["queue.json", "snapshot.json"])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.isEmpty)

        await model.larder?.sync()
        #expect(model.account == nil)
        #expect(model.signedOutLostChanges == 1)

        model.restoreFromKeychain()
        #expect(model.account == nil)
        #expect(model.larder == nil)
    }

    @Test @MainActor func activeWhileSignedInChangesNothing() async throws {
        defer { Keychain.delete() }
        let (model, transport, _) = try await signedIn()
        let larder = try #require(model.larder)
        let other = Account(server: server, token: "other-token", memberId: member, deviceId: device)
        try Keychain.save(other)

        model.restoreFromKeychain()

        #expect(model.account == account)
        #expect(model.larder === larder)
        #expect(Keychain.load() == other)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.count == 3)
    }

    @Test @MainActor func restoredAccountBeatsOpenRedeem() async throws {
        defer { Keychain.delete() }
        let directory = try seededDirectory()
        let transport = FakeTransport([compatible, .hold, signedOut, synced])
        let model = AppModel(transport: transport, dataDirectory: directory)
        // On another server than the restored account, so that the revoke shows which server it goes to.
        let dropped = Invite(server: try #require(URL(string: "https://other.example.test")), code: "code")
        let redeeming = Task { await model.signIn(dropped, deviceName: "iPhone") }
        try #require(await waitUntil { await transport.requests.count == 2 })

        try Keychain.save(account)
        model.restoreFromKeychain()
        let larder = model.larder

        await transport.release(status: 200, json: redeemJSON(token: "late-token"))

        #expect(await redeeming.value == .alreadySignedIn(name: "Alex"))
        #expect(model.account == account)
        #expect(Keychain.load() == account)
        #expect(model.larder === larder)
        #expect(model.larder?.pending.count == 1)
        #expect(try contents(directory).contains("queue.json"))
        #expect(await revokeShows(transport))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.count == 3)
        #expect(await sent(transport, token: "late-token") == ["POST other.example.test/v1/signout"])
    }

    @Test @MainActor func emptyKeychainKeepsOpenRedeem() async throws {
        defer { Keychain.delete() }
        let transport = FakeTransport([compatible, .hold, synced])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())
        let redeeming = try await openSignIn(model, transport)

        model.restoreFromKeychain()
        #expect(model.account == nil)

        await transport.release(status: 200, json: redeemJSON(token: "test-token"))

        #expect(await redeeming.value == nil)
        #expect(model.account == account)
        #expect(Keychain.load() == account)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.count == 3)
    }

    @Test @MainActor func overtakenCheckRedeemsNothing() async throws {
        defer { Keychain.delete() }
        let transport = FakeTransport([.hold, compatible, .answer(status: 401, json: #"{"error":"invalid_invite"}"#)])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())
        let first = Task { await model.signIn(invite, deviceName: "iPhone") }
        try #require(await waitUntil { await transport.requests.count == 1 })
        #expect(await model.signIn(invite, deviceName: "iPhone") == .invalidInvite)

        await transport.release(status: 200, json: compatibleJSON)

        #expect(await first.value == .overtaken)
        #expect(model.account == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await paths(transport) == ["/v1/version", "/v1/version", "/v1/invites/redeem"])
    }

    @Test @MainActor func inviteLinkBeforeRestoreIsNotKept() throws {
        defer { Keychain.delete() }
        let model = AppModel(transport: FakeTransport([]), dataDirectory: try temporaryDirectory())
        model.open(try #require(URL(string: example)))
        #expect(model.pendingInvite != nil)

        try Keychain.save(account)
        model.restoreFromKeychain()

        #expect(model.pendingInvite == nil)
        // The host, because this directory has no snapshot.
        #expect(model.alreadySignedInAs == "lists.example.test")
    }

    @Test @MainActor func fixtureLeavesKeychainAndFilesAlone() async throws {
        defer { Keychain.delete() }
        try Keychain.save(account)
        let marker = AppModel.defaultDataDirectory.appending(path: newID())
        try Data().write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }

        let model = AppModel.fixture()
        #expect(model.account?.server.absoluteString == "https://fixture.invalid")
        #expect(model.account?.memberId == member)

        #expect(await model.signOut(force: true) == .done)
        model.restoreFromKeychain()

        #expect(model.account == nil)
        #expect(Keychain.load() == account)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test @MainActor func fixtureStartsFresh() async throws {
        let first = AppModel.fixture()
        let larder = try #require(first.larder)
        await larder.sync()
        let view = try #require(larder.view)
        let list = try #require(view.myList)
        try larder.perform([Op(.entryAdd, id: newID(), listId: list.id, text: "Only in the first")])
        await larder.sync()
        #expect(larder.pending.isEmpty)
        #expect(larder.view?.entries.contains { $0.text == "Only in the first" } == true)

        let second = AppModel.fixture()
        let other = try #require(second.larder)
        #expect(other.pending.isEmpty)
        await other.sync()
        #expect(other.view != nil)
        #expect(other.view?.entries.contains { $0.text == "Only in the first" } == false)
    }

    @Test @MainActor func demoStartsLeavesAndStartsFresh() async throws {
        let model = AppModel(transport: FakeTransport([]), dataDirectory: try temporaryDirectory())
        model.startDemo()
        let demo = try #require(model.demo)
        let larder = try #require(demo.larder)
        await larder.sync()
        let ids = try #require(larder.view).entries.map(\.id)
        #expect(demo.isDemo)
        #expect(demo.account?.server.absoluteString == "https://fixture.invalid")
        let list = try #require(larder.view?.myList)
        try larder.perform([Op(.entryAdd, id: newID(), listId: list.id, text: "Only in the first")])
        await larder.sync()
        #expect(larder.view?.entries.contains { $0.text == "Only in the first" } == true)
        let directory = try #require(demo.demoDirectory)

        demo.leaveDemo()

        #expect(model.demo == nil)
        #expect(model.account == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        model.startDemo()
        let again = try #require(model.demo)
        let other = try #require(again.larder)
        await other.sync()
        #expect(other.view?.entries.map(\.id) == ids)
        #expect(other.view?.entries.contains { $0.text == "Only in the first" } == false)
        again.leaveDemo()
    }

    @Test @MainActor func demoTouchesNoServerKeychainOrRealFolder() async throws {
        defer { Keychain.delete() }
        let directory = try seededDirectory()
        let transport = FakeTransport([])
        let model = AppModel(transport: transport, dataDirectory: directory)
        // As a locked launch leaves it: in the Keychain, but not signed in.
        try Keychain.save(account)
        let marker = AppModel.defaultDataDirectory.appending(path: newID())
        try Data().write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }

        model.startDemo()
        let demo = try #require(model.demo)
        let larder = try #require(demo.larder)
        await larder.sync()
        let list = try #require(larder.view?.myList)
        try larder.perform([Op(.entryAdd, id: newID(), listId: list.id, text: "Tea")])

        #expect(await demo.signOut(force: false) == .done)

        #expect(model.demo == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.requests.isEmpty)
        #expect(Keychain.load() == account)
        #expect(try contents(directory).sorted() == ["queue.json", "snapshot.json"])
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    /// The demo's fake server accepts it although Alex is the household's only admin, and it ends the demo as Leave does.
    @Test @MainActor func demoDeleteAccountEndsDemo() async throws {
        let transport = FakeTransport([])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())
        model.startDemo()
        let demo = try #require(model.demo)
        let directory = try #require(demo.demoDirectory)

        #expect(await demo.deleteAccount() == nil)

        #expect(model.demo == nil)
        #expect(demo.account == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(await transport.requests.isEmpty)
    }

    @Test @MainActor func demoStartsOnlySignedOut() async throws {
        defer { Keychain.delete() }
        let signedOutModel = AppModel(transport: FakeTransport([]), dataDirectory: try temporaryDirectory())
        signedOutModel.startDemo()
        let demo = try #require(signedOutModel.demo)
        demo.startDemo()
        #expect(demo.demo == nil)
        signedOutModel.startDemo()
        #expect(signedOutModel.demo === demo)
        demo.leaveDemo()

        let (model, _, _) = try await signedIn()
        model.startDemo()
        #expect(model.demo == nil)
    }

    @Test @MainActor func demoOvertakesOpenSignIn() async throws {
        defer { Keychain.delete() }
        let transport = FakeTransport([compatible, .hold, signedOut])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())
        let redeeming = try await openSignIn(model, transport)

        model.startDemo()
        let demo = try #require(model.demo)
        await transport.release(status: 200, json: redeemJSON(token: "late-token"))

        #expect(await redeeming.value == .overtaken)
        #expect(model.account == nil)
        #expect(Keychain.load() == nil)
        #expect(model.demo === demo)
        // The device the late answer created is signed out on its own server.
        #expect(await revokeShows(transport))
        demo.leaveDemo()
    }

    @Test @MainActor func signInAfterDemo() async throws {
        defer { Keychain.delete() }
        let transport = FakeTransport([compatible, redeemed(), synced])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())
        model.startDemo()
        try #require(model.demo).leaveDemo()

        #expect(await model.signIn(invite, deviceName: "iPhone") == nil)

        #expect(model.account == account)
        #expect(Keychain.load() == account)
        #expect(await transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.host() ?? "")\($0.url?.path ?? "")" } == [
            "GET lists.example.test/v1/version", "POST lists.example.test/v1/invites/redeem", "POST lists.example.test/v1/sync",
        ])
    }

    @Test @MainActor func scopeDrivesAddTarget() throws {
        let model = AppModel(transport: FakeTransport([]), dataDirectory: try temporaryDirectory())
        #expect(model.scope == .myView)
        #expect(model.addTarget == nil)

        model.scope = .list("shared")
        #expect(model.addTarget == "shared")

        model.scope = .myView
        #expect(model.addTarget == nil)

        model.addTarget = "picked"
        model.scope = .myView
        #expect(model.addTarget == "picked")
    }

    @Test @MainActor func scopeResetsAfterFiveMinutes() throws {
        let model = AppModel(transport: FakeTransport([]), dataDirectory: try temporaryDirectory())
        let left = Date(timeIntervalSince1970: 1_000_000)

        model.scope = .list("shared")
        model.didEnterBackground(now: left)
        model.didBecomeActive(now: left.addingTimeInterval(300))
        #expect(model.scope == .list("shared"))
        #expect(model.addTarget == "shared")

        model.didEnterBackground(now: left)
        model.didBecomeActive(now: left.addingTimeInterval(301))
        #expect(model.scope == .myView)
        #expect(model.addTarget == nil)

        model.addTarget = "picked"
        model.didEnterBackground(now: left)
        model.didBecomeActive(now: left.addingTimeInterval(300))
        #expect(model.addTarget == "picked")

        model.didEnterBackground(now: left)
        model.didBecomeActive(now: left.addingTimeInterval(301))
        #expect(model.scope == .myView)
        #expect(model.addTarget == nil)

        // Becoming active without having left changes nothing, however late it is.
        model.scope = .list("shared")
        model.didBecomeActive(now: left.addingTimeInterval(1000))
        #expect(model.scope == .list("shared"))
    }

    @Test @MainActor func wipeResetsScope() async throws {
        defer { Keychain.delete() }
        let (model, _, _) = try await signedIn([signedOut])
        model.scope = .list("shared")
        #expect(await model.signOut(force: true) == .done)
        #expect(model.scope == .myView)
        #expect(model.addTarget == nil)

        let (picked, _, _) = try await signedIn([signedOut])
        picked.addTarget = "picked"
        #expect(await picked.signOut(force: true) == .done)
        #expect(picked.addTarget == nil)
    }

    // `checkServer()` stands in for an activation and for Refresh, and `larder.sync()` for the root's minute loop and
    // pull-to-refresh.

    @Test @MainActor func openCheckHoldsSyncs() async throws {
        defer { Keychain.delete() }
        let (model, transport, _) = try await signedIn([.hold, synced])
        let larder = try #require(model.larder)
        larder.syncDelay = .milliseconds(10)
        let checking = Task { await model.checkServer() }
        try #require(await waitUntil { await transport.requests.count == 4 })

        let op = tea()
        try larder.perform([op])
        await larder.sync()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await paths(transport) == ["/v1/version", "/v1/invites/redeem", "/v1/sync", "/v1/version"])
        #expect(model.incompatibility == nil)
        #expect(larder.pending.map(\.op) == [op])

        await transport.release(status: 200, json: compatibleJSON)

        #expect(await checking.value == .compatible(minimumServerVersion))
        let request = try #require(await transport.requests.last)
        #expect(request.url?.path == "/v1/sync")
        #expect(try JSON.decoder.decode(SyncBody.self, from: try #require(request.httpBody)).ops == [op])
        #expect(larder.pending.isEmpty)
        #expect(!larder.isHeld)
    }

    @Test @MainActor func incompatibleServerBlocks() async throws {
        defer { Keychain.delete() }
        let cases: [(FakeTransport.Step, Incompatibility)] = [
            (tooOld, .serverTooOld(Version(0, 0, 0))),
            (oldServer, .serverTooOld(nil)),
            (tooNew, .appTooOld(Version(supportedServerMajor + 1, 0, 0))),
        ]
        for (answer, expected) in cases {
            let (model, transport, directory) = try await signedIn([answer, answer])
            let larder = try #require(model.larder)

            #expect(await model.checkServer() == .incompatible(expected))
            #expect(model.incompatibility == expected)

            larder.syncDelay = .zero
            let op = tea()
            try larder.perform([op])
            await larder.sync()
            #expect(await model.checkServer() == .incompatible(expected))
            try await Task.sleep(for: .milliseconds(50))
            #expect(await paths(transport) == ["/v1/version", "/v1/invites/redeem", "/v1/sync", "/v1/version", "/v1/version"])
            #expect(model.incompatibility == expected)
            #expect(model.account == account)
            #expect(larder.pending.map(\.op) == [op])
            #expect(LocalFiles(directory: directory).load().queue.map(\.op) == [op])
        }
    }

    @Test @MainActor func uncheckedServerDoesNotBlock() async throws {
        defer { Keychain.delete() }
        let cases: [(FakeTransport.Step, ServerCompatibility)] = [
            (offline, .couldNotCheck(.offline(.noNetwork))),
            (.answer(status: 500, json: #"{"error":"internal"}"#), .couldNotCheck(.server(code: "internal"))),
            (.answer(status: 200, json: "{}"), .couldNotCheck(nil)),
        ]
        for (answer, expected) in cases {
            let (model, transport, _) = try await signedIn([answer, synced])
            let larder = try #require(model.larder)
            let op = tea()
            try larder.perform([op])

            #expect(await model.checkServer() == expected)

            #expect(model.incompatibility == nil)
            #expect(!larder.isHeld)
            let request = try #require(await transport.requests.last)
            #expect(request.url?.path == "/v1/sync")
            #expect(try JSON.decoder.decode(SyncBody.self, from: try #require(request.httpBody)).ops == [op])
            #expect(larder.pending.isEmpty)
        }
    }

    @Test @MainActor func refreshUnblocksOnlyWhenCompatible() async throws {
        defer { Keychain.delete() }
        let (model, transport, _) = try await signedIn([oldServer, tooOld, offline, compatible, synced])
        let larder = try #require(model.larder)
        #expect(await model.checkServer() == .incompatible(.serverTooOld(nil)))
        let op = tea()
        try larder.perform([op])

        #expect(await model.checkServer() == .incompatible(.serverTooOld(Version(0, 0, 0))))
        #expect(model.incompatibility == .serverTooOld(Version(0, 0, 0)))
        #expect(await model.checkServer() == .couldNotCheck(.offline(.noNetwork)))
        #expect(model.incompatibility == .serverTooOld(Version(0, 0, 0)))
        #expect(larder.isHeld)
        #expect(await paths(transport).count(where: { $0 == "/v1/sync" }) == 1)

        #expect(await model.checkServer() == .compatible(minimumServerVersion))

        #expect(model.incompatibility == nil)
        #expect(!larder.isHeld)
        let request = try #require(await transport.requests.last)
        #expect(request.url?.path == "/v1/sync")
        #expect(try JSON.decoder.decode(SyncBody.self, from: try #require(request.httpBody)).ops == [op])
        #expect(larder.pending.isEmpty)
    }

    @Test @MainActor func signOutWhileBlocked() async throws {
        defer { Keychain.delete() }
        let (model, transport, directory) = try await signedIn([oldServer, signedOut])
        try model.larder?.perform([tea()])
        await model.checkServer()
        try #require(model.incompatibility == .serverTooOld(nil))

        #expect(await model.signOut(force: true) == .done)

        #expect(model.incompatibility == nil)
        #expect(model.account == nil)
        #expect(model.larder == nil)
        #expect(Keychain.load() == nil)
        #expect(try contents(directory) == [])
        #expect(await revokeShows(transport))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await paths(transport) == ["/v1/version", "/v1/invites/redeem", "/v1/sync", "/v1/version", "/v1/signout"])
    }

    @Test @MainActor func signInChecksServerFirst() async throws {
        defer { Keychain.delete() }
        let cases: [(FakeTransport.Step, Incompatibility)] = [
            (oldServer, .serverTooOld(nil)),
            (tooNew, .appTooOld(Version(supportedServerMajor + 1, 0, 0))),
        ]
        for (answer, expected) in cases {
            let transport = FakeTransport([answer])
            let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())

            #expect(await model.signIn(invite, deviceName: "iPhone") == .incompatible(expected, server: server))

            let requests = await transport.requests
            #expect(requests.map(\.url?.path) == ["/v1/version"])
            #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(model.account == nil)
            #expect(model.incompatibility == nil)
            #expect(Keychain.load() == nil)
        }

        // Couldn't check: the redeem goes ahead.
        let transport = FakeTransport([offline, redeemed(), synced])
        let model = AppModel(transport: transport, dataDirectory: try temporaryDirectory())
        #expect(await model.signIn(invite, deviceName: "iPhone") == nil)
        #expect(await paths(transport) == ["/v1/version", "/v1/invites/redeem", "/v1/sync"])
        #expect(model.account == account)
        #expect(model.incompatibility == nil)
    }

    @Test @MainActor func lateIncompatibleAnswerChangesNothing() async throws {
        defer { Keychain.delete() }

        // After a sign-out, the welcome screen stays.
        let (model, transport, _) = try await signedIn([.hold, signedOut])
        let checking = Task { await model.checkServer() }
        try #require(await waitUntil { await transport.requests.count == 4 })
        #expect(await model.signOut(force: true) == .done)
        try #require(await revokeShows(transport))
        await transport.release(status: 404, json: "404 page not found\n")
        _ = await checking.value
        #expect(model.incompatibility == nil)
        #expect(model.account == nil)
        #expect(model.larder == nil)

        // After another account signed in, it stays unblocked and syncs.
        let (next, nextTransport, _) = try await signedIn([.hold, signedOut, compatible, redeemed(token: "next-token"), synced, synced])
        let nextChecking = Task { await next.checkServer() }
        try #require(await waitUntil { await nextTransport.requests.count == 4 })
        #expect(await next.signOut(force: true) == .done)
        try #require(await revokeShows(nextTransport))
        #expect(await next.signIn(invite, deviceName: "iPhone") == nil)
        let larder = try #require(next.larder)
        await nextTransport.release(status: 404, json: "404 page not found\n")
        _ = await nextChecking.value
        #expect(next.incompatibility == nil)
        #expect(next.account?.token == "next-token")
        #expect(!larder.isHeld)
        await larder.sync()
        #expect(await nextTransport.requests.last?.url?.path == "/v1/sync")
        #expect(await nextTransport.requests.count == 9)
    }
}

/// A missing catalog key would otherwise show "1 changes" with no failure.
@Test func copyTexts() {
    #expect(signInErrorText(.invalidInvite) == "This invite can't be used. Ask for a new one.")
    #expect(signInErrorText(.inviteExpired) == "This invite has expired. Ask for a new one.")
    #expect(signInErrorText(.inviteRedeemed) == "This invite was already used. Ask for a new one.")
    #expect(signInErrorText(.rateLimited) == "Too many sign-in attempts on this server. Try again in a minute.")
    #expect(signInErrorText(.alreadySignedIn(name: "Alex")) == "This iPhone is already signed in as Alex. Sign out first to use this invite.")
    #expect(signInErrorText(.failed(.offline(.refused), host: "lists.example.test")) == "lists.example.test refused the connection.")
    #expect(signInErrorText(.failed(.unexpected(status: 502), host: "lists.example.test")) == "lists.example.test answered with HTTP status 502.")
    #expect(signInErrorText(.keychainFailed(status: errSecInteractionNotAllowed)) == "Couldn't save the sign-in in this iPhone's Keychain: OSStatus -25308.")
    #expect(signInErrorText(.keychainFailed(status: nil)) == "Couldn't save the sign-in in this iPhone's Keychain.")
    #expect(signInErrorText(.overtaken) == "A newer sign-in took over from this one.")
    #expect(signedOutText(lostChanges: 0) == "This iPhone was signed out.")
    #expect(signedOutText(lostChanges: 1) == "This iPhone was signed out. 1 change that wasn't sent yet is lost.")
    #expect(signedOutText(lostChanges: 2) == "This iPhone was signed out. 2 changes that weren't sent yet are lost.")
    #expect(unsentChangesText(1) == "1 change hasn't been sent yet. Sign out and lose it?")
    #expect(unsentChangesText(2) == "2 changes haven't been sent yet. Sign out and lose them?")
    #expect(signOutAnywayText(.server(code: "rate_limited"), host: "lists.example.test") == "lists.example.test limited this iPhone's requests: too many in the past minute. Sign out anyway? This deletes everything on this iPhone. Ask an admin to remove this device from the household.")
    let reason = "“lists.example.test” certificate is not trusted"
    #expect(signInErrorText(.certificateRefused(host: "lists.example.test", reason: reason)) == "This iPhone refused the certificate of lists.example.test: “lists.example.test” certificate is not trusted.")
    #expect(signInErrorText(.certificateRefused(host: "lists.example.test", reason: nil)) == "This iPhone refused the certificate of lists.example.test.")
    #expect(offlineText(failure: .certificateRefused(reason: reason), host: "lists.example.test", pending: 0) == "This iPhone refused the certificate of lists.example.test: “lists.example.test” certificate is not trusted. No changes are waiting to be sent.")
    #expect(offlineText(failure: .certificateRefused(reason: nil), host: "lists.example.test", pending: 2) == "This iPhone refused the certificate of lists.example.test. 2 changes are waiting to be sent.")
    #expect(signOutAnywayText(.certificateRefused(reason: nil), host: "lists.example.test") == "This iPhone refused the certificate of lists.example.test. Sign out anyway? This deletes everything on this iPhone. Ask an admin to remove this device from the household.")
    let deletes = "Your list and its entries are deleted, and all your devices are signed out. Entries on shared lists stay."
    #expect(deleteAccountText(0) == deletes)
    #expect(deleteAccountText(1) == deletes + " 1 change hasn't been sent yet and will be lost.")
    #expect(deleteAccountText(2) == deletes + " 2 changes haven't been sent yet and will be lost.")
    #expect(deleteAccountFailureText(.server(code: "last_admin"), host: "lists.example.test") == "You're the household's only admin. Make another member an admin first, under Members & devices.")
    #expect(deleteAccountFailureText(.offline(.refused), host: "lists.example.test") == "Needs a connection to your server. lists.example.test refused the connection.")
}

@Test func compatibilityTexts() {
    let host = "lists.example.test"
    #expect(incompatibleText(.serverTooOld(Version(0, 0, 9)), host: host) == "The server at lists.example.test runs PocketLarder 0.0.9. This app needs \(minimumServerVersion) or newer. Ask your admin to update the server.")
    #expect(incompatibleText(.serverTooOld(nil), host: host) == "The server at lists.example.test answered 404 to GET /v1/version, so it runs a PocketLarder version older than 0.1.0. Ask your admin to update the server.")
    #expect(incompatibleText(.appTooOld(Version(1, 0, 0)), host: host) == "The server at lists.example.test runs PocketLarder 1.0.0, which this app doesn't support yet. Update PocketLarder from the App Store.")
    #expect(signInErrorText(.incompatible(.serverTooOld(nil), server: server)) == incompatibleText(.serverTooOld(nil), host: host))
    #expect(blockedSignOutText(0) == "Sign out of this iPhone? This deletes everything on this iPhone.")
    #expect(blockedSignOutText(2) == "2 changes haven't been sent yet. Sign out and lose them?")
    #expect(oldServerText(host: host) == "The server at lists.example.test answered 404 to GET /v1/version, so it runs a PocketLarder version older than 0.1.0.")
    #expect(versionCheckFailureText(nil, host: host) == "lists.example.test answered GET /v1/version, but not with a version of the form MAJOR.MINOR.PATCH.")
    #expect(versionCheckFailureText(.unexpected(status: 502), host: host) == "lists.example.test answered with HTTP status 502.")
    #expect(versionCheckFailureText(.offline(.timedOut), host: host) == "The request to lists.example.test timed out.")
}
