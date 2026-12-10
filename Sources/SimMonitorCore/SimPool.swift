import Foundation

/// A lease on a simulator from the shared `simpool` pool that agents on this machine draw from.
public struct PoolClaim: Hashable, Sendable {
    public var owner: String
    public var claimedAt: Date?
    public var expiresAt: Date
    public var note: String?

    public init(owner: String, claimedAt: Date? = nil, expiresAt: Date, note: String? = nil) {
        self.owner = owner
        self.claimedAt = claimedAt
        self.expiresAt = expiresAt
        self.note = note
    }

    /// Whole minutes left on the lease, the way `simpool status` counts them.
    public func minutesLeft(at now: Date = .now) -> Int {
        max(0, Int(expiresAt.timeIntervalSince(now)) / 60)
    }
}

/// Reads the state `simpool` keeps in ~/.local/state/sim-pool/state.json. The pool is
/// optional: with no state file there are simply no claims.
public enum SimPool {
    public static let statePath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/state/sim-pool/state.json").path

    /// Current claims keyed by UDID. Leases that have run out are left out, since simpool
    /// drops them the next time it runs.
    public static func claims(at now: Date = .now) -> [String: PoolClaim] {
        guard let data = FileManager.default.contents(atPath: statePath) else { return [:] }
        return (try? parseClaims(data, at: now)) ?? [:]
    }

    public static func parseClaims(_ data: Data, at now: Date = .now) throws -> [String: PoolClaim] {
        let state = try JSONDecoder().decode(State.self, from: data)
        var result: [String: PoolClaim] = [:]
        for (udid, device) in state.devices {
            guard let claim = device.claim, let owner = claim.owner, let expires = claim.expires_at else { continue }
            let expiresAt = Date(timeIntervalSince1970: expires)
            guard expiresAt > now else { continue }
            result[udid.uppercased()] = PoolClaim(
                owner: owner,
                claimedAt: claim.claimed_at.map(Date.init(timeIntervalSince1970:)),
                expiresAt: expiresAt,
                note: claim.note.flatMap { $0.isEmpty ? nil : $0 }
            )
        }
        return result
    }

    private struct State: Decodable {
        var devices: [String: Device]
    }

    private struct Device: Decodable {
        var claim: Claim?
    }

    private struct Claim: Decodable {
        var owner: String?
        var claimed_at: Double?
        var expires_at: Double?
        var note: String?
    }
}
