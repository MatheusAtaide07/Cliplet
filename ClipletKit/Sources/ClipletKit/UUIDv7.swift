import Foundation

/// Entry and device ids are UUIDv7 (time-ordered), like `uuid::Uuid::now_v7()` on Linux, and
/// written the same way: lowercase and hyphenated. Foundation's `UUID()` is v4, so this builds
/// one by hand (RFC 9562): 48-bit Unix milliseconds, version 7, variant 10, the rest random.
public enum UUIDv7 {
    public static func generate(now: Date = Date()) -> String {
        let ms = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        var b = [UInt8](repeating: 0, count: 16)
        for i in 0..<6 {
            b[i] = UInt8(truncatingIfNeeded: ms >> (8 * (5 - i)))
        }
        var rng = SystemRandomNumberGenerator()
        for i in 6..<16 {
            b[i] = UInt8.random(in: 0...255, using: &rng)
        }
        b[6] = (b[6] & 0x0F) | 0x70 // version 7
        b[8] = (b[8] & 0x3F) | 0x80 // variant 10
        let uuid = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                               b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        return uuid.uuidString.lowercased()
    }
}
