import Foundation
import XCTest
@testable import InstanceMCPCore

/// Deterministic, zero-dependency property tests for `OwnerRuntimePolicy`, `LeaseCap`,
/// and `SessionTokenStore` (openabdev/openab-computer#458).
///
/// Uses a local `SplitMix64` PRNG so every run is fast (< 1s) and reproducible.
/// On any invariant failure, the message prints the exact `seed`, `iteration`/`step`,
/// and input/trace needed to reproduce it.
final class PropertyTests: XCTestCase {
    private static let baseSeed: UInt64 = 0x0AB0_0458_2026_1219

    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func bool(_ num: UInt64, _ den: UInt64) -> Bool {
            (nextUInt64() % den) < num
        }

        mutating func range(_ upper: Int) -> Int {
            Int(nextUInt64() % UInt64(upper))
        }

        mutating func pick<T>(_ items: [T]) -> T {
            items[range(items.count)]
        }
    }

    // MARK: 1. OwnerRuntimePolicy URL property test

    private enum HostKind: CustomStringConvertible {
        case literalAllowed
        case nonCgnatIPv4
        case disallowedIPv6
        case hostname

        var description: String {
            switch self {
            case .literalAllowed: return "literalAllowed"
            case .nonCgnatIPv4: return "nonCgnatIPv4"
            case .disallowedIPv6: return "disallowedIPv6"
            case .hostname: return "hostname"
            }
        }
    }

    private func genHost(_ rng: inout SplitMix64) -> (String, HostKind) {
        switch rng.range(6) {
        case 0:
            return (rng.pick(["localhost", "LOCALHOST", "LocalHost"]), .literalAllowed)
        case 1:
            if rng.bool(1, 2) {
                let b = rng.nextUInt64() % 256
                let c = rng.nextUInt64() % 256
                let d = rng.nextUInt64() % 256
                return ("127.\(b).\(c).\(d)", .literalAllowed)
            } else {
                let b = 64 + (rng.nextUInt64() % 64)
                let c = rng.nextUInt64() % 256
                let d = rng.nextUInt64() % 256
                return ("100.\(b).\(c).\(d)", .literalAllowed)
            }
        case 2:
            return ("[::1]", .literalAllowed)
        case 3:
            let presets = [
                "100.63.255.255",
                "100.128.0.0",
                "126.255.255.255",
                "128.0.0.1",
                "198.51.100.1",
                "203.0.113.1",
                "192.0.2.1",
                "8.8.8.8",
                "0.0.0.0",
            ]
            if rng.bool(1, 2) {
                return (rng.pick(presets), .nonCgnatIPv4)
            }
            while true {
                let a = rng.nextUInt64() % 256
                let b = rng.nextUInt64() % 256
                let c = rng.nextUInt64() % 256
                let d = rng.nextUInt64() % 256
                let isAllowed = a == 127 || (a == 100 && (64...127).contains(b))
                if !isAllowed {
                    return ("\(a).\(b).\(c).\(d)", .nonCgnatIPv4)
                }
            }
        case 4:
            return (rng.pick(["[::2]", "[fe80::1]", "[fd7a:115c:a1e0::1]", "[2001:db8::1]"]), .disallowedIPv6)
        default:
            return (rng.pick([
                "peer.tail1234.ts.net",
                "self.tail1234.ts.net",
                "unknown.tail1234.ts.net",
                "pod.example.test",
                "evil.com",
                "localhost.evil.com",
                "127.0.0.1.evil.com",
            ]), .hostname)
        }
    }

    func testOwnerRuntimePolicyURLProperties() {
        let seed = Self.baseSeed ^ 0x1
        var rng = SplitMix64(seed: seed)
        let schemes = ["ws", "wss", "http", "https", "WSS", "WS", "HTTP", "HTTPS", "ftp"]
        let userinfos = ["user@", "user:pass@", "@"]
        let validPorts = ["", ":443", ":8443", ":1", ":65535", ":0"]
        let invalidPorts = [":65536", ":99999", ":abc", ":123456"]
        let paths = ["", "/", "/tools/attach", "/a/b"]
        let queries = ["?", "?a=1", "?token=secret"]
        let fragments = ["#", "#frag"]

        for iter in 0..<1000 {
            let scheme = rng.pick(schemes)
            let userinfo = rng.bool(1, 3) ? rng.pick(userinfos) : ""
            let (host, hostKind) = genHost(&rng)
            let portValid = !rng.bool(1, 6)
            let port = portValid ? rng.pick(validPorts) : rng.pick(invalidPorts)
            let path = rng.pick(paths)
            let query = rng.bool(1, 3) ? rng.pick(queries) : ""
            let fragment = rng.bool(1, 3) ? rng.pick(fragments) : ""

            let urlString = "\(scheme)://\(userinfo)\(host)\(port)\(path)\(query)\(fragment)"
            let isWSS = scheme.lowercased() == "wss"
            let structuralOK = isWSS && userinfo.isEmpty && query.isEmpty && fragment.isEmpty && portValid
            let expectedLiteralAllow = structuralOK && hostKind == .literalAllowed

            let gotString = OwnerRuntimePolicy.allowedString(urlString)
            XCTAssertEqual(
                gotString,
                expectedLiteralAllow,
                "seed=0x\(String(seed, radix: 16)) iter=\(iter) url=\(urlString) hostKind=\(hostKind) structuralOK=\(structuralOK)"
            )

            if let url = URL(string: urlString) {
                let gotURL = OwnerRuntimePolicy.allowed(url, tailnetHostVerified: false)
                XCTAssertEqual(
                    gotURL,
                    expectedLiteralAllow,
                    "seed=0x\(String(seed, radix: 16)) iter=\(iter) url=\(urlString) unverified allowed(URL) mismatch"
                )
            }
        }
    }

    // MARK: 2. LeaseCap grammar property test

    private func oracleLeaseCapParse(_ text: String, minSecs: Int, maxSecs: Int) -> Int? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 2, bytes.count <= 10, let unit = bytes.last else { return nil }
        let digits = bytes.dropLast()
        guard digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        let mult: Int
        switch unit {
        case UInt8(ascii: "s"): mult = 1
        case UInt8(ascii: "m"): mult = 60
        case UInt8(ascii: "h"): mult = 3600
        case UInt8(ascii: "d"): mult = 86_400
        default: return nil
        }
        guard let n = Int(String(decoding: digits, as: UTF8.self)) else { return nil }
        let (secs, overflow) = n.multipliedReportingOverflow(by: mult)
        guard !overflow, (minSecs...maxSecs).contains(secs) else { return nil }
        return secs
    }

    func testLeaseCapGrammarProperties() throws {
        let doc = try loadConformanceVector("lease_cap_vectors.json")
        let minSecs = try XCTUnwrap(doc["min_secs"] as? Int)
        let maxSecs = try XCTUnwrap(doc["max_secs"] as? Int)

        let seed = Self.baseSeed ^ 0x2
        var rng = SplitMix64(seed: seed)
        let validUnits = ["s", "m", "h", "d"]
        let badUnits = ["S", "M", "H", "D", "w", "y", "x", " "]
        let boundaryNums = [
            0, 1, 59, 60, 61, 3599, 3600, 3601,
            86_399, 86_400, 86_401, 8759, 8760, 8761,
            364, 365, 366, 525_599, 525_600, 525_601,
            31_535_999, 31_536_000, 31_536_001, 999_999_999,
        ]

        for iter in 0..<1000 {
            let input: String
            switch rng.range(10) {
            case 0...3:
                let n = rng.pick(boundaryNums)
                let u = rng.pick(validUnits)
                var s = "\(n)"
                if rng.bool(1, 3), s.count < 9 {
                    s = "0" + s
                }
                input = s + u
            case 4...5:
                let len = 1 + rng.range(9)
                var s = ""
                for _ in 0..<len {
                    s.append(String(rng.range(10)))
                }
                input = s + rng.pick(validUnits)
            case 6:
                input = "\(rng.pick(boundaryNums))\(rng.pick(badUnits))"
            case 7:
                let n = rng.pick(boundaryNums)
                let u = rng.pick(validUnits)
                switch rng.range(7) {
                case 0: input = " \(n)\(u)"
                case 1: input = "\(n)\(u) "
                case 2: input = "+\(n)\(u)"
                case 3: input = "-\(n)\(u)"
                case 4: input = "\(n).5\(u)"
                case 5: input = "\(n)"
                default: input = u
                }
            case 8:
                let len = 10 + rng.range(5)
                var s = ""
                for _ in 0..<len {
                    s.append(String(rng.range(10)))
                }
                input = s + rng.pick(validUnits)
            default:
                input = rng.bool(1, 2) ? "" : "\u{0661}\(rng.pick(validUnits))"
            }

            let expected = oracleLeaseCapParse(input, minSecs: minSecs, maxSecs: maxSecs)
            let got = LeaseCap.parse(input)
            XCTAssertEqual(
                got,
                expected,
                "seed=0x\(String(seed, radix: 16)) iter=\(iter) input=\(String(reflecting: input)): got \(String(describing: got)), want \(String(describing: expected))"
            )
            if expected == nil {
                XCTAssertNil(
                    got,
                    "seed=0x\(String(seed, radix: 16)) iter=\(iter) input=\(String(reflecting: input)): invalid input was clamped to \(String(describing: got))"
                )
            }
        }
    }

    // MARK: 3. SessionTokenStore revocation state machine property test

    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval

        init(start: TimeInterval) {
            self.current = start
        }

        func now() -> Date {
            lock.lock()
            let t = current
            lock.unlock()
            return Date(timeIntervalSince1970: t)
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            current += seconds
            lock.unlock()
        }

        func timestamp() -> TimeInterval {
            lock.lock()
            let t = current
            lock.unlock()
            return t
        }
    }

    private struct ModelToken {
        let token: String
        let grantId: String? // nil => session token
        let principal: String
        let expiresAt: TimeInterval
        let generation: UInt64
        var revoked: Bool
    }

    func testSessionTokenStoreRevocationStateMachineProperties() throws {
        let grantIds = ["g0", "g1", "g2", "g3", "g4"]
        let principals = ["alice@example.com", "bob@example.com"]

        for run in 0..<20 {
            let seed = Self.baseSeed ^ 0x3000 ^ UInt64(run)
            var rng = SplitMix64(seed: seed)
            let clock = FakeClock(start: 1_700_000_000)
            let store = SessionTokenStore(
                defaultSessionTTL: 300,
                maxSessionTTL: 3600,
                maxEntries: 2048,
                clock: { clock.now() }
            )

            var currentGen: UInt64 = 1
            var tokens: [ModelToken] = []
            var trace: [String] = []

            for step in 0..<80 {
                let op = rng.range(10)
                switch op {
                case 0...3:
                    let gid = rng.pick(grantIds)
                    let principal = rng.pick(principals)
                    let ttl = TimeInterval(5 + (rng.nextUInt64() % 120))
                    let scope = AttachCapabilityScope(
                        session: "prop-session",
                        grantId: gid,
                        profile: .observe,
                        runtime: "wss://127.0.0.1:9"
                    )
                    let minted = try store.mintAttachCapability(
                        scope: scope,
                        principal: principal,
                        ttl: ttl,
                        expectedGeneration: currentGen
                    )
                    let exp = clock.timestamp() + ttl
                    trace.append("step \(step): mint_cap idx=\(tokens.count) grant=\(gid) exp=\(exp) gen=\(currentGen)")
                    tokens.append(ModelToken(
                        token: minted.token,
                        grantId: gid,
                        principal: principal,
                        expiresAt: exp,
                        generation: currentGen,
                        revoked: false
                    ))
                case 4:
                    let principal = rng.pick(principals)
                    let ttl = TimeInterval(30 + (rng.nextUInt64() % 120))
                    let minted = try store.mintSession(principal: principal, ttl: ttl)
                    let exp = clock.timestamp() + ttl
                    trace.append("step \(step): mint_session idx=\(tokens.count) exp=\(exp) gen=\(currentGen)")
                    tokens.append(ModelToken(
                        token: minted.token,
                        grantId: nil,
                        principal: principal,
                        expiresAt: exp,
                        generation: currentGen,
                        revoked: false
                    ))
                case 5...6:
                    let gid = rng.pick(grantIds)
                    let removed = store.revokeGrant(gid)
                    trace.append("step \(step): revoke_grant grant=\(gid) removed=\(removed)")
                    for i in tokens.indices where tokens[i].grantId == gid {
                        tokens[i].revoked = true
                    }
                    for (idx, t) in tokens.enumerated() where t.grantId == gid {
                        XCTAssertNil(
                            store.verify(t.token),
                            "seed=0x\(String(seed, radix: 16)) step=\(step): revoked grant \(gid) token idx=\(idx) still verified!\ntrace:\n\(trace.joined(separator: "\n"))"
                        )
                    }
                case 7:
                    if !tokens.isEmpty {
                        let idx = rng.range(tokens.count)
                        store.revoke(token: tokens[idx].token)
                        tokens[idx].revoked = true
                        trace.append("step \(step): revoke_single idx=\(idx)")
                    }
                case 8:
                    let delta = TimeInterval(1 + (rng.nextUInt64() % 45))
                    clock.advance(by: delta)
                    trace.append("step \(step): advance_clock +\(delta) => now=\(clock.timestamp())")
                default:
                    if rng.bool(1, 10) {
                        currentGen = store.bumpGeneration()
                        trace.append("step \(step): bump_generation => gen=\(currentGen)")
                        for i in tokens.indices {
                            tokens[i].revoked = true
                        }
                    } else if !tokens.isEmpty {
                        let idx = rng.range(tokens.count)
                        let t = tokens[idx]
                        let wantValid = !t.revoked && t.generation == currentGen && t.expiresAt > clock.timestamp()
                        let got = store.verify(t.token)
                        trace.append("step \(step): verify idx=\(idx) wantValid=\(wantValid) gotNil=\(got == nil)")
                        XCTAssertEqual(
                            got != nil,
                            wantValid,
                            "seed=0x\(String(seed, radix: 16)) step=\(step): token idx=\(idx) verify mismatch\ntrace:\n\(trace.joined(separator: "\n"))"
                        )
                    }
                }

                let now = clock.timestamp()
                for (idx, t) in tokens.enumerated() {
                    let wantValid = !t.revoked && t.generation == currentGen && t.expiresAt > now
                    let got = store.verify(t.token)
                    if wantValid {
                        guard let verified = got else {
                            XCTFail("seed=0x\(String(seed, radix: 16)) step=\(step): live token idx=\(idx) grant=\(String(describing: t.grantId)) returned nil!\ntrace:\n\(trace.joined(separator: "\n"))")
                            return
                        }
                        XCTAssertEqual(
                            verified.principal,
                            t.principal,
                            "seed=0x\(String(seed, radix: 16)) step=\(step): principal mismatch on idx=\(idx)\ntrace:\n\(trace.joined(separator: "\n"))"
                        )
                        XCTAssertEqual(
                            verified.generation,
                            t.generation,
                            "seed=0x\(String(seed, radix: 16)) step=\(step): generation mismatch on idx=\(idx)\ntrace:\n\(trace.joined(separator: "\n"))"
                        )
                        if let gid = t.grantId {
                            XCTAssertEqual(
                                verified.scope,
                                .attachCapability(AttachCapabilityScope(
                                    session: "prop-session",
                                    grantId: gid,
                                    profile: .observe,
                                    runtime: "wss://127.0.0.1:9"
                                )),
                                "seed=0x\(String(seed, radix: 16)) step=\(step): scope mismatch on idx=\(idx) want_grant=\(gid)\ntrace:\n\(trace.joined(separator: "\n"))"
                            )
                        } else {
                            XCTAssertEqual(
                                verified.scope,
                                .session,
                                "seed=0x\(String(seed, radix: 16)) step=\(step): scope mismatch on idx=\(idx) want=session\ntrace:\n\(trace.joined(separator: "\n"))"
                            )
                        }
                    } else {
                        XCTAssertNil(
                            got,
                            "seed=0x\(String(seed, radix: 16)) step=\(step): invalid token idx=\(idx) grant=\(String(describing: t.grantId)) still verified!\ntrace:\n\(trace.joined(separator: "\n"))"
                        )
                    }
                }
            }
        }
    }
}
