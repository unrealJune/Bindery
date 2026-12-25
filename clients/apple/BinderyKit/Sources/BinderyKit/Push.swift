import Foundation

/// Telling the server where to reach this device (docs/CLIENT-API.md §3.7).
///
/// What is here is the part that is not UIKit: what a token looks like on the wire, which of
/// Apple's two networks issued it, and the exchange with the server. Asking the system for
/// the token, and what to do when a push arrives, belong to the app.
public enum Push {
    public static let capability = "push"
    public static let provider = "apns"

    public static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    /// Which of Apple's networks a build's tokens belong to.
    ///
    /// A build run from Xcode, and any signed with a development profile, gets tokens from
    /// the sandbox; everything else from production. The profile says which, and a build
    /// from the App Store or TestFlight has no profile at all.
    public static func environment(provisioningProfile: Data?) -> String {
        guard let profile = provisioningProfile,
              let start = profile.range(of: Data("<plist".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: profile[start.lowerBound..<end.upperBound], format: nil),
              let entitlements = (plist as? [String: Any])?["Entitlements"] as? [String: Any],
              let environment = entitlements["aps-environment"] as? String
        else { return "production" }
        return environment == "development" ? "development" : "production"
    }

    /// Registers `token` when the server sends through Apple. False when it does not, or
    /// could not be asked: the app then keeps announcing what its own sync finds.
    public static func register(_ token: Data, with api: BinderyAPI, provisioningProfile: Data?) async -> Bool {
        do {
            let session = try await api.sessionInfo()
            guard session.capabilities?.contains(capability) == true,
                  session.push?.providers?.contains(provider) == true else { return false }
            try await api.registerPush(token: hex(token), environment: environment(provisioningProfile: provisioningProfile))
            return true
        } catch {
            return false
        }
    }
}
