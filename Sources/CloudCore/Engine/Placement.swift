import Foundation

/// Space one account can accept right now.
///
///     available = Google-reported free − reserve − already promised to pending uploads
public struct AccountCapacity: Hashable, Sendable {
    public var accountId: String
    public var eligible: Bool
    public var ineligibleReason: String?
    /// nil = unlimited storage.
    public var googleFree: Int64?
    public var reserve: Int64
    public var promised: Int64

    public init(accountId: String, eligible: Bool, ineligibleReason: String? = nil, googleFree: Int64?,
                reserve: Int64, promised: Int64) {
        self.accountId = accountId; self.eligible = eligible; self.ineligibleReason = ineligibleReason
        self.googleFree = googleFree; self.reserve = reserve; self.promised = promised
    }

    public var available: Int64 {
        guard let googleFree else { return Int64.max }
        return max(0, googleFree - reserve - promised)
    }
}

public enum PlacementDecision: Equatable, Sendable {
    case account(String)
    /// Nothing fits. `shortfall` is how much more space the best account would need.
    case noFit(shortfall: Int64, bestAccountId: String?)
}

public enum Placement {
    /// Builds capacities from accounts and current promises.
    /// - Parameter automatic: true for My Files saves, where the "Allow automatic uploads"
    ///   switch applies. False when the user picked the account explicitly.
    public static func capacities(accounts: [Account], promised: [String: Int64], automatic: Bool) -> [AccountCapacity] {
        accounts.map { a in
            var reason: String?
            if a.status == .disconnected { reason = "Disconnected" }
            else if a.status == .needsReconnect { reason = "Needs reconnection" }
            else if automatic && !a.autoUpload { reason = "Automatic uploads are off" }
            else if a.quota == nil { reason = "Storage not checked yet" }
            // quota.free is nil for unlimited plans; a missing quota is treated as 0 (ineligible anyway).
            let free: Int64? = a.quota == nil ? 0 : a.quota!.free
            return AccountCapacity(accountId: a.id, eligible: reason == nil, ineligibleReason: reason,
                                   googleFree: free, reserve: a.reserveBytes, promised: promised[a.id] ?? 0)
        }
    }

    /// Rules, in order:
    /// 1. Only eligible accounts (connected, automatic uploads allowed).
    /// 2. Prefer accounts that already hold this folder's files, if the file fits.
    /// 3. Otherwise the eligible account with the most available space.
    /// 4. Files are never split; if nothing fits, report the exact shortfall.
    public static func choose(size: Int64, capacities: [AccountCapacity], preferred: [String] = []) -> PlacementDecision {
        let eligible = capacities.filter(\.eligible)
        for p in preferred {
            if let c = eligible.first(where: { $0.accountId == p }), c.available >= size { return .account(p) }
        }
        // Stable tie-break: first in list order wins among equals.
        var best: AccountCapacity?
        for c in eligible where best == nil || c.available > best!.available { best = c }
        guard let best else { return .noFit(shortfall: size, bestAccountId: nil) }
        if best.available >= size { return .account(best.accountId) }
        return .noFit(shortfall: size - best.available, bestAccountId: best.accountId)
    }

    public struct BatchFile: Sendable {
        public var id: String
        public var size: Int64
        public var preferred: [String]
        public init(id: String, size: Int64, preferred: [String] = []) {
            self.id = id; self.size = size; self.preferred = preferred
        }
    }

    /// Places several files at once without promising the same space twice. Larger files are
    /// placed first (better packing); results come back in the input order.
    public static func planBatch(_ files: [BatchFile], capacities: [AccountCapacity]) -> [(id: String, decision: PlacementDecision)] {
        var caps = capacities
        var decisions: [String: PlacementDecision] = [:]
        for f in files.sorted(by: { $0.size > $1.size }) {
            let d = choose(size: f.size, capacities: caps, preferred: f.preferred)
            if case .account(let a) = d, let i = caps.firstIndex(where: { $0.accountId == a }) {
                caps[i].promised += f.size
            }
            decisions[f.id] = d
        }
        return files.map { ($0.id, decisions[$0.id]!) }
    }

    /// Largest single file that fits somewhere, and total usable space.
    public static func summary(_ capacities: [AccountCapacity]) -> (usable: Int64, largestFile: Int64) {
        let eligible = capacities.filter(\.eligible)
        let largest = eligible.map(\.available).max() ?? 0
        let usable = eligible.reduce(Int64(0)) { sum, c in
            c.available == Int64.max || sum == Int64.max ? Int64.max : sum + c.available
        }
        return (usable, largest)
    }
}
