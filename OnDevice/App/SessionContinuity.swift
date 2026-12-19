import Foundation
import CellUse
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Connection recovery never owns an input grant and can never replay a task.
struct ConnectionRecovery {
    var enabled = false
    private(set) var attempts = 0
    mutating func ready() { attempts = 0 }
    // Both a new request and a previously scheduled retry must join a live
    // connection. Never replace one just because a PNG is late.
    static func canReconnect(_ state: PhoneConnectionState) -> Bool {
        switch state {
        case .idle: return true
        case .needsAction(let issue):
            return [.tunnel, .unreachable, .screenUnavailable, .inputUnavailable,
                   .connectionLost, .failed].contains(issue)
        default: return false
        }
    }

    mutating func delay(for state: PhoneConnectionState) -> Int? {
        guard enabled, Self.canReconnect(state) else { return nil }
        let delay = [1, 2, 4, 8, 15, 30][min(attempts, 5)]
        attempts += 1
        return delay
    }
}

/// Compare downsampled luminance, ignoring the clock and home indicator. Approval also
/// checks the tapped region: a tiny changed button must not pass a global percentage test.
struct ScreenEvidence {
    static let width = 96, height = 192
    let pixels: [UInt8]
    init(pixels: [UInt8]) { self.pixels = pixels }
    #if canImport(CoreGraphics)
    init?(image: CGImage) {
        var pixels = [UInt8](repeating: 0, count: Self.width * Self.height)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: Self.width, height: Self.height,
                bitsPerComponent: 8, bytesPerRow: Self.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
            return true
        }
        guard rendered else { return nil }
        self.pixels = pixels
    }
    #endif
    func matches(_ other: Self, target: (Double, Double)? = nil) -> Bool {
        guard pixels.count == Self.width * Self.height, other.pixels.count == pixels.count else { return false }
        let first = Self.height / 10, last = Self.height * 96 / 100
        var changed = 0
        for y in first..<last {
            for x in 0..<Self.width {
                let i = y * Self.width + x
                if abs(Int(pixels[i]) - Int(other.pixels[i])) > 22 { changed += 1 }
            }
        }
        guard changed * 100 < (last - first) * Self.width else { return false }
        if let (x, y) = target {
            let cx = Int(x * Double(Self.width)), cy = Int(y * Double(Self.height))
            for py in max(0, cy - 7)..<min(Self.height, cy + 8) {
                for px in max(0, cx - 7)..<min(Self.width, cx + 8) {
                    let i = py * Self.width + px
                    if abs(Int(pixels[i]) - Int(other.pixels[i])) > 22 { return false }
                }
            }
        }
        return true
    }
}
