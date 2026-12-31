import Foundation

/// A QR code of up to 62 bytes (version 4, 33 × 33 modules, error correction M): enough for what pairing puts in one.
struct QrCode {
    static let size = 33
    /// By row, true where it is dark.
    let modules: [[Bool]]

    /// nil if the text is too long.
    init?(_ text: String) {
        let bytes = Array(text.utf8)
        guard bytes.count <= 62 else { return nil }
        let words = Self.interleaved(Self.dataWords(bytes))

        var grid = [[Bool]](repeating: [Bool](repeating: false, count: Self.size), count: Self.size)
        var taken = grid
        func set(_ x: Int, _ y: Int, _ dark: Bool) {
            guard (0..<Self.size).contains(x), (0..<Self.size).contains(y) else { return }
            (grid[y][x], taken[y][x]) = (dark, true)
        }
        // The three big squares with the light line around them, the small one, and the dotted lines between them.
        for (cx, cy) in [(3, 3), (Self.size - 4, 3), (3, Self.size - 4)] {
            for dy in -4...4 { for dx in -4...4 { let ring = max(abs(dx), abs(dy)); set(cx + dx, cy + dy, ring != 2 && ring != 4) } }
        }
        for dy in -2...2 { for dx in -2...2 { set(26 + dx, 26 + dy, max(abs(dx), abs(dy)) != 1) } }
        for index in 8..<(Self.size - 8) { set(index, 6, index % 2 == 0); set(6, index, index % 2 == 0) }

        // Error correction M (00) and mask 0, with their own error correction, twice.
        var remainder = 0
        for _ in 0..<10 { remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537) }
        let format = (0 << 10 | remainder) ^ 0x5412
        func bit(_ index: Int) -> Bool { format >> index & 1 == 1 }
        for index in 0..<6 { set(8, index, bit(index)) }
        set(8, 7, bit(6)); set(8, 8, bit(7)); set(7, 8, bit(8))
        for index in 9..<15 { set(14 - index, 8, bit(index)) }
        for index in 0..<8 { set(Self.size - 1 - index, 8, bit(index)) }
        for index in 8..<15 { set(8, Self.size - 15 + index, bit(index)) }
        set(8, Self.size - 8, true)

        // The data in columns of two from the right, up and down, but not on the dotted column.
        var next = 0
        for right in stride(from: Self.size - 1, through: 1, by: -2) {
            let right = right <= 6 ? right - 1 : right
            for step in 0..<Self.size {
                let upwards = (right + 1) & 2 == 0
                let y = upwards ? Self.size - 1 - step : step
                for x in [right, right - 1] where !taken[y][x] {
                    let dark = next < words.count * 8 && words[next >> 3] >> (7 - next & 7) & 1 == 1
                    next += 1
                    grid[y][x] = dark != ((x + y) % 2 == 0)
                }
            }
        }
        modules = grid
    }

    /// Byte mode, the length, the bytes, and filling up to 64.
    private static func dataWords(_ bytes: [UInt8]) -> [UInt8] {
        var bits: [Bool] = []
        func put(_ value: Int, _ count: Int) { for index in (0..<count).reversed() { bits.append(value >> index & 1 == 1) } }
        put(4, 4)
        put(bytes.count, 8)
        for byte in bytes { put(Int(byte), 8) }
        put(0, min(4, 64 * 8 - bits.count))
        put(0, (8 - bits.count % 8) % 8)
        var words = stride(from: 0, to: bits.count, by: 8).map { start in bits[start..<(start + 8)].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) } }
        var filler: UInt8 = 0xEC
        while words.count < 64 { words.append(filler); filler ^= 0xEC ^ 0x11 }
        return words
    }

    /// Two blocks of 32 with 18 for error correction each, taken in turns.
    private static func interleaved(_ data: [UInt8]) -> [UInt8] {
        let blocks = [Array(data[0..<32]), Array(data[32..<64])], checks = blocks.map(errorCorrection)
        return (0..<32).flatMap { index in blocks.map { $0[index] } } + (0..<18).flatMap { index in checks.map { $0[index] } }
    }

    /// Reed-Solomon over GF(256) with 0x11D.
    private static func errorCorrection(_ data: [UInt8]) -> [UInt8] {
        func times(_ a: UInt8, _ b: UInt8) -> UInt8 {
            var product = 0
            for index in (0..<8).reversed() {
                product = (product << 1) ^ ((product >> 7) * 0x11D)
                if b >> index & 1 == 1 { product ^= Int(a) }
            }
            return UInt8(product)
        }
        var divisor = [UInt8](repeating: 0, count: 17) + [1], root: UInt8 = 1
        for _ in 0..<18 {
            for index in 0..<18 { divisor[index] = times(divisor[index], root) ^ (index + 1 < 18 ? divisor[index + 1] : 0) }
            root = times(root, 2)
        }
        var rest = [UInt8](repeating: 0, count: 18)
        for byte in data {
            let factor = byte ^ rest.removeFirst()
            rest.append(0)
            for index in 0..<18 { rest[index] ^= times(divisor[index], factor) }
        }
        return rest
    }
}
