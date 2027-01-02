"""Exercise production SkinBackgroundImageCache key derivation, reuse, eviction, invalid inputs, and cancellation."""

import sys
import unittest

from swift_probe import ROOT, run_swift, section


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class SkinBackgroundImageCacheTests(unittest.TestCase):
    def test_cache_key_reuse_eviction_invalid_urls_and_cancellation(self):
        appearance = (ROOT / "Apps/SharedKeyboard/KeyboardAppearance.swift").read_text(encoding="utf-8")
        cache_source = section(
            appearance,
            "enum SkinBackgroundImageCache {",
            "\nprivate struct KeyboardAppearanceKey:",
        )

        module = (
            r"""
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

final class UIImage: @unchecked Sendable {
    let cgImage: CGImage?
    let size: CGSize
    let scale: CGFloat
    let isPrepared: Bool

    private static let lock = NSLock()
    nonisolated(unsafe) static var decodeCount = 0
    nonisolated(unsafe) static var prepareCount = 0
    nonisolated(unsafe) static var onDecodeStarted: DispatchSemaphore?
    nonisolated(unsafe) static var decodeGate: DispatchSemaphore?

    init?(data: Data) {
        let (started, gate) = Self.lock.withLock { () -> (DispatchSemaphore?, DispatchSemaphore?) in
            Self.decodeCount += 1
            return (Self.onDecodeStarted, Self.decodeGate)
        }
        started?.signal()
        gate?.wait()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let cg = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        self.cgImage = cg
        self.size = CGSize(width: cg.width, height: cg.height)
        self.scale = 1
        self.isPrepared = false
    }

    private init(cgImage: CGImage?, size: CGSize, scale: CGFloat, isPrepared: Bool) {
        self.cgImage = cgImage
        self.size = size
        self.scale = scale
        self.isPrepared = isPrepared
    }

    func preparingForDisplay() -> UIImage? {
        Self.lock.withLock { Self.prepareCount += 1 }
        return UIImage(cgImage: cgImage, size: size, scale: scale, isPrepared: true)
    }

    static func resetCounters() {
        lock.withLock {
            decodeCount = 0
            prepareCount = 0
            onDecodeStarted = nil
            decodeGate = nil
        }
    }

    static func configureGate(started: DispatchSemaphore?, gate: DispatchSemaphore?) {
        lock.withLock {
            onDecodeStarted = started
            decodeGate = gate
        }
    }

    static var counts: (decode: Int, prepare: Int) {
        lock.withLock { (decodeCount, prepareCount) }
    }
}

struct SkinDefinition: Sendable {
    struct Variants: Sendable {
        var light: Variant?
        var dark: Variant?
    }
    struct Variant: Sendable {
        var background: Background?
    }
    struct Background: Sendable {
        var type = "solid"
        var image: String?
    }
    var variants = Variants()
}
"""
            + "\n"
            + cache_source
        )

        checks = r"""
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

func makePNGDataURL(width: Int, height: Int, seed: UInt32) -> String {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    var state = seed
    for i in stride(from: 0, to: pixels.count, by: 4) {
        state = state &* 1_664_525 &+ 1_013_904_223
        pixels[i] = UInt8(truncatingIfNeeded: state >> 24)
        pixels[i + 1] = UInt8(truncatingIfNeeded: state >> 16)
        pixels[i + 2] = UInt8(truncatingIfNeeded: state >> 8)
        pixels[i + 3] = 255
    }
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    let cgImage: CGImage = pixels.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        return context.makeImage()!
    }
    let out = NSMutableData()
    let destination = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, cgImage, nil)
    precondition(CGImageDestinationFinalize(destination))
    return "data:image/png;base64," + (out as Data).base64EncodedString()
}

@main
struct Probe {
    static func main() async {
        // 1. Cache key derivation: compact, deterministic, matches SHA-256 + byte length, distinguishes 1-byte edits.
        let urlA = makePNGDataURL(width: 8, height: 8, seed: 1)
        let urlB = makePNGDataURL(width: 8, height: 8, seed: 2)
        let keyA1 = SkinBackgroundImageCache.cacheKey(for: urlA)
        let keyA2 = SkinBackgroundImageCache.cacheKey(for: urlA)
        let keyB = SkinBackgroundImageCache.cacheKey(for: urlB)
        precondition(keyA1 == keyA2, "Cache key must be deterministic")
        precondition(keyA1 != keyB, "Distinct payloads must produce distinct cache keys")
        let expectedHash = SHA256.hash(data: Data(urlA.utf8)).map { String(format: "%02x", $0) }.joined()
        precondition(keyA1 == "\(urlA.utf8.count):\(expectedHash)", "Cache key must be '<byteCount>:<sha256>'")

        // Same-length 1-byte difference must produce a distinct key.
        var mutatedBytes = Array(urlA.utf8)
        mutatedBytes[mutatedBytes.count - 2] = mutatedBytes[mutatedBytes.count - 2] == UInt8(ascii: "A")
            ? UInt8(ascii: "B") : UInt8(ascii: "A")
        let mutatedURL = String(decoding: mutatedBytes, as: UTF8.self)
        precondition(mutatedURL.utf8.count == urlA.utf8.count)
        precondition(SkinBackgroundImageCache.cacheKey(for: mutatedURL) != keyA1)

        // 2. Invalid data URLs return nil without crashing or caching.
        UIImage.resetCounters()
        let invalidURLs: [String?] = [
            nil,
            "",
            "not-a-data-url",
            "data:image/png;base64,",
            "data:image/png;base64,!!!not-base64!!!",
            "data:image/png;base64,aGVsbG8=",
        ]
        for invalid in invalidURLs {
            precondition(SkinBackgroundImageCache.cachedImage(for: invalid) == nil)
            precondition(SkinBackgroundImageCache.decodeAndCache(invalid) == nil)
            precondition(SkinBackgroundImageCache.cachedImage(for: invalid) == nil)
        }
        precondition(UIImage.counts.prepare == 0, "Invalid payloads must never be prepared or cached")

        // 3. Cache hit reuse and preparingForDisplay().
        UIImage.resetCounters()
        precondition(SkinBackgroundImageCache.cachedImage(for: urlA) == nil)
        let decodedA = SkinBackgroundImageCache.decodeAndCache(urlA)
        precondition(decodedA != nil && decodedA!.isPrepared, "Decoded image must be prepared for display")
        precondition(UIImage.counts.decode == 1 && UIImage.counts.prepare == 1)

        let hit1 = SkinBackgroundImageCache.cachedImage(for: urlA)
        let hit2 = SkinBackgroundImageCache.decodeAndCache(urlA)
        precondition(hit1 === decodedA && hit2 === decodedA, "Repeated lookups must reuse cached instance")
        precondition(UIImage.counts.decode == 1 && UIImage.counts.prepare == 1, "Cache hits must not re-decode")

        // 4. prewarm(skin:) warms light and dark image backgrounds and ignores non-image variants.
        UIImage.resetCounters()
        let lightURL = makePNGDataURL(width: 8, height: 8, seed: 10)
        let darkURL = makePNGDataURL(width: 8, height: 8, seed: 11)
        var skin = SkinDefinition()
        skin.variants.light = SkinDefinition.Variant(background: SkinDefinition.Background(type: "image", image: lightURL))
        skin.variants.dark = SkinDefinition.Variant(background: SkinDefinition.Background(type: "image", image: darkURL))
        SkinBackgroundImageCache.prewarm(skin: skin)
        precondition(SkinBackgroundImageCache.cachedImage(for: lightURL) != nil)
        precondition(SkinBackgroundImageCache.cachedImage(for: darkURL) != nil)
        precondition(UIImage.counts.decode == 2 && UIImage.counts.prepare == 2)

        var solidSkin = SkinDefinition()
        solidSkin.variants.light = SkinDefinition.Variant(background: SkinDefinition.Background(type: "solid", image: urlB))
        SkinBackgroundImageCache.prewarm(skin: solidSkin)
        precondition(UIImage.counts.decode == 2, "Non-image backgrounds must not be decoded during prewarm")

        // 5. countLimit eviction.
        precondition(SkinBackgroundImageCache.countLimit > 0)
        let totalEntries = SkinBackgroundImageCache.countLimit + 4
        var evictionURLs: [String] = []
        for index in 0..<totalEntries {
            let url = makePNGDataURL(width: 8, height: 8, seed: UInt32(100 + index))
            evictionURLs.append(url)
            precondition(SkinBackgroundImageCache.decodeAndCache(url) != nil)
        }
        let surviving = evictionURLs.filter { SkinBackgroundImageCache.cachedImage(for: $0) != nil }.count
        precondition(
            surviving <= SkinBackgroundImageCache.countLimit,
            "Expected at most \(SkinBackgroundImageCache.countLimit) cached entries, found \(surviving)"
        )

        // 6. Task cancellation when background.image changes mid-decode.
        let slowURL = makePNGDataURL(width: 12, height: 12, seed: 201)
        let nextURL = makePNGDataURL(width: 12, height: 12, seed: 202)
        UIImage.resetCounters()
        let started = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        UIImage.configureGate(started: started, gate: gate)

        actor TrayState {
            var activePayload: String?
            var displayedImage: UIImage?
            func setActive(_ payload: String?) { activePayload = payload }
            func apply(_ image: UIImage?, expected: String) {
                guard activePayload == expected else { return }
                displayedImage = image
            }
        }
        let tray = TrayState()
        await tray.setActive(slowURL)

        let firstTask = Task {
            let image = await SkinBackgroundImageCache.decodeOffMain(slowURL)
            guard !Task.isCancelled else { return }
            await tray.apply(image, expected: slowURL)
        }
        precondition(started.wait(timeout: .now() + 5) == .success, "First decode task did not start")

        // Simulate rapid selection change before first decode finishes.
        await tray.setActive(nextURL)
        firstTask.cancel()
        UIImage.configureGate(started: nil, gate: nil)
        gate.signal()

        let secondTask = Task {
            let image = await SkinBackgroundImageCache.decodeOffMain(nextURL)
            guard !Task.isCancelled else { return }
            await tray.apply(image, expected: nextURL)
        }
        await firstTask.value
        await secondTask.value

        let finalImage = await tray.displayedImage
        let cachedNext = SkinBackgroundImageCache.cachedImage(for: nextURL)
        precondition(finalImage != nil && finalImage === cachedNext, "Stale cancelled decode must not overwrite newer selection")

        // Pre-cancelled task must skip decode completely.
        let preCancelledURL = makePNGDataURL(width: 8, height: 8, seed: 203)
        UIImage.resetCounters()
        let cancelledTask = Task<UIImage?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await SkinBackgroundImageCache.decodeOffMain(preCancelledURL)
        }
        precondition(await cancelledTask.value == nil)
        precondition(UIImage.counts.decode == 0, "Pre-cancelled decodeOffMain must not decode")

        // 7. Large (1 MB - 2 MB) base64 payload: compact key + zero re-decoding on repeated hits.
        let largeURL = makePNGDataURL(width: 768, height: 384, seed: 999)
        precondition(largeURL.utf8.count >= 1_000_000, "Expected >= 1 MB base64 payload, got \(largeURL.utf8.count)")
        let largeKey = SkinBackgroundImageCache.cacheKey(for: largeURL)
        precondition(largeKey.utf8.count < 100, "Cache key must remain compact for multi-MB payloads")

        UIImage.resetCounters()
        let coldStart = ContinuousClock.now
        let largeImage = SkinBackgroundImageCache.decodeAndCache(largeURL)
        let coldElapsed = coldStart.duration(to: .now)
        precondition(largeImage != nil && largeImage!.isPrepared)
        precondition(UIImage.counts.decode == 1 && UIImage.counts.prepare == 1)

        let hitStart = ContinuousClock.now
        for _ in 0..<25 {
            let hit = SkinBackgroundImageCache.cachedImage(for: largeURL)
            precondition(hit === largeImage)
        }
        let hitElapsed = hitStart.duration(to: .now)
        precondition(UIImage.counts.decode == 1 && UIImage.counts.prepare == 1, "Repeated hits must do zero decoding")
        print(
            "skin background image cache checks passed "
                + "(payload=\(largeURL.utf8.count)B cold=\(coldElapsed) 25x-hit=\(hitElapsed))"
        )
    }
}
"""
        print(run_swift(module, checks, prefix="skin-background-image-cache", library=True), end="")


if __name__ == "__main__":
    unittest.main()
