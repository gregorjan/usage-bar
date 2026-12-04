import Foundation
import Testing
@testable import UsageBar

struct LoopbackTests {
    private let port: UInt16 = 18455

    private func callback(_ query: String) async throws -> String {
        let url = URL(string: "http://127.0.0.1:\(port)/auth/callback?\(query)")!
        return String(decoding: try await URLSession.shared.data(from: url).0, as: UTF8.self)
    }

    @Test func newerSignInSupersedesPendingOneAndIgnoresItsCallback() async throws {
        let loopback = Loopback()
        let first = Task { try await loopback.waitForCode(port: port, path: "/auth/callback", state: "first") }
        try await Task.sleep(for: .milliseconds(200))
        let second = Task { try await loopback.waitForCode(port: port, path: "/auth/callback", state: "second") }

        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await callback("code=stale&state=first").contains("outdated"))
        #expect(try await callback("code=fresh&state=second").contains("close this tab"))
        #expect(try await second.value["code"] == "fresh")
    }

    @Test func busyPortFailsInsteadOfHanging() async throws {
        let holder = Loopback()
        let held = Task { try await holder.waitForCode(port: port + 1, path: "/auth/callback", state: "held") }
        try await Task.sleep(for: .milliseconds(200))

        let blocked = Loopback()
        await #expect(throws: (any Error).self) {
            try await blocked.waitForCode(port: port + 1, path: "/auth/callback", state: "blocked")
        }
        await holder.stop()
        await #expect(throws: CancellationError.self) { try await held.value }
    }
}
