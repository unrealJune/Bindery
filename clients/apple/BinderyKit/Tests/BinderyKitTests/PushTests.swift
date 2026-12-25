import Foundation
import Testing
@testable import BinderyKit

// With SyncTests, and so one at a time with everything else that answers as the server.
extension SyncTests {
    var pushToken: Data { Data([0x00, 0x0f, 0xa0, 0xff]) }

    func pushAPI() -> BinderyAPI {
        StubServer.log = []
        return BinderyAPI(server: "http://stub.test", token: "secret", session: StubServer.session())!
    }

    func pushSession(_ extra: String) -> Data {
        Data("""
        {"api":{"version":"1.3"},"server":{"name":"Test","version":"1"},"device":{"id":"d"}\(extra)}
        """.utf8)
    }

    func pushProfile(_ environment: String?) -> Data {
        let entitlement = environment.map { "<key>aps-environment</key><string>\($0)</string>" } ?? ""
        // A real profile is a signed envelope with the property list somewhere inside it.
        return Data([0x30, 0x82, 0x00]) + Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Entitlements</key><dict>\(entitlement)</dict></dict></plist>
        """.utf8) + Data([0x00, 0xff])
    }

    @Test func aTokenIsSentAsHexadecimal() {
        #expect(Push.hex(pushToken) == "000fa0ff")
    }

    @Test func theProfileSaysWhichOfApplesNetworksIssuedTheToken() {
        #expect(Push.environment(provisioningProfile: pushProfile("development")) == "development")
        #expect(Push.environment(provisioningProfile: pushProfile("production")) == "production")
        // The App Store and TestFlight ship no profile; a profile without push is not ours to guess at.
        #expect(Push.environment(provisioningProfile: nil) == "production")
        #expect(Push.environment(provisioningProfile: pushProfile(nil)) == "production")
        #expect(Push.environment(provisioningProfile: Data("not a profile".utf8)) == "production")
    }

    @Test func registersWithAServerThatSendsThroughApple() async throws {
        let sent = Sent()
        let answer = pushSession(#","capabilities":["progress","push"],"push":{"providers":["apns"]}"#)
        StubServer.handler = { request, body in
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer secret" else { return .init(status: 401) }
            if request.httpMethod == "PUT" { sent.body = body; return .init(status: 204) }
            return .init(body: answer)
        }

        #expect(await Push.register(pushToken, with: pushAPI(), provisioningProfile: pushProfile("development")))
        #expect(StubServer.log == ["GET /client/v1", "PUT /client/v1/device/push"])

        let data = try #require(sent.body)
        let body = try JSONSerialization.jsonObject(with: data) as? [String: String]
        #expect(body == ["provider": "apns", "token": "000fa0ff", "environment": "development"])
    }

    @Test func leavesAServerAloneThatDoesNotOfferPush() async {
        for extra in [#","capabilities":["progress"]"#, #","capabilities":["push"],"push":{"providers":["fcm"]}"#, ""] {
            let answer = pushSession(extra)
            StubServer.handler = { _, _ in .init(body: answer) }

            #expect(await Push.register(pushToken, with: pushAPI(), provisioningProfile: nil) == false)
            #expect(StubServer.log == ["GET /client/v1"])
        }
    }

    @Test func aRefusalIsNotARegistration() async {
        let answer = pushSession(#","capabilities":["push"],"push":{"providers":["apns"]}"#)
        StubServer.handler = { request, _ in request.httpMethod == "PUT" ? .init(status: 400) : .init(body: answer) }

        #expect(await Push.register(pushToken, with: pushAPI(), provisioningProfile: nil) == false)
    }

    @Test func unregisteringIsADelete() async throws {
        StubServer.handler = { _, _ in .init(status: 204) }
        try await pushAPI().unregisterPush()
        #expect(StubServer.log == ["DELETE /client/v1/device/push"])
    }
}

private final class Sent: @unchecked Sendable {
    var body: Data?
}
