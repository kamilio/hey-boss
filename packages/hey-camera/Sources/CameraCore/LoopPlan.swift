import AVFoundation
import CryptoKit

/// A bounded search near both ends preserves most of a longer take.
public struct LoopPlan: Codable, Sendable {
    public let start: Double
    public let end: Double
    public let overlap: Double
    public var duration: Double { end - start - overlap }
    struct Sample { let time: Double; let pixels: [Float] }
    private struct Cached: Codable {
        let modified: Date
        let size: Int
        let version: Int
        let plan: LoopPlan
    }
    static func cacheURL(for url: URL) -> URL {
        let key = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hey Camera/Loops/\(key).plist")
    }
    static func prepare(asset: AVURLAsset, duration: Double) async throws -> LoopPlan {
        let loopified = (try? await LoopifiedVideo.contains(asset)) ?? false
        try Task.checkCancellation()
        if loopified { return LoopPlan(start: 0, end: duration, overlap: 0) }
        let values = try asset.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let cache = cacheURL(for: asset.url)
        if let data = try? Data(contentsOf: cache), let saved = try? PropertyListDecoder().decode(Cached.self, from: data),
           saved.version == 2, saved.modified == values.contentModificationDate, saved.size == values.fileSize,
           saved.plan.start >= 0, saved.plan.end <= duration, saved.plan.overlap > 0,
           saved.plan.duration > 0, saved.plan.duration.isFinite { return saved.plan }
        var plan = LoopPlan(start: 0, end: duration, overlap: min(0.2, duration * 0.08))
        if duration >= 2 {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 64, height: 36)
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            do {
                let edge = min(3, duration * 0.1), last = duration - 1.0 / 30
                let head = try await samples(generator, from: 0, through: edge + 0.2, step: 0.1)
                let tail = try await samples(generator, from: max(0, last - edge - 0.2), through: last, step: 0.1)
                plan = choose(head: head, tail: tail, duration: duration) ?? plan
                let fineHead = try await samples(generator, from: max(0, plan.start - 0.1), through: min(edge, plan.start + 0.1) + 0.2, step: 1.0 / 30)
                let fineTail = try await samples(generator, from: max(last - edge - 0.2, plan.end - 0.3), through: min(last, plan.end + 0.1), step: 1.0 / 30)
                plan = choose(head: fineHead, tail: fineTail, duration: duration) ?? plan
            } catch {
                try Task.checkCancellation()
                // A playable movie may have gaps at thumbnail times. Keep the simple join.
            }
        }
        try Task.checkCancellation()
        if let modified = values.contentModificationDate, let size = values.fileSize {
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListEncoder().encode(Cached(modified: modified, size: size, version: 2, plan: plan)) {
                try? data.write(to: cache, options: .atomic)
            }
        }
        return plan
    }
    private static func samples(_ generator: AVAssetImageGenerator, from start: Double, through end: Double, step: Double) async throws -> [Sample] {
        var result: [Sample] = []
        for index in 0...max(0, Int(((end - start) / step).rounded(.down))) {
            try Task.checkCancellation()
            let image = try await withTaskCancellationHandler {
                try await generator.image(at: CMTime(seconds: start + Double(index) * step, preferredTimescale: 600))
            } onCancel: { generator.cancelAllCGImageGeneration() }
            if let previous = result.last, image.actualTime.seconds <= previous.time { continue }
            var bytes = [UInt8](repeating: 0, count: 64 * 36)
            bytes.withUnsafeMutableBytes { pointer in
                let context = CGContext(data: pointer.baseAddress, width: 64, height: 36, bitsPerComponent: 8,
                    bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
                context.interpolationQuality = .medium
                context.draw(image.image, in: CGRect(x: 0, y: 0, width: 64, height: 36))
            }
            result.append(Sample(time: image.actualTime.seconds, pixels: bytes.map { Float($0) / 255 }))
        }
        return result
    }
    static func choose(head: [Sample], tail: [Sample], duration: Double) -> LoopPlan? {
        guard let headEnd = head.last?.time, let tailEnd = tail.last?.time else { return nil }
        var best: LoopPlan?, bestCost = Float.infinity
        for first in head where first.time + 0.2 <= headEnd + 0.001 {
            for last in tail where last.time + 0.2 <= tailEnd + 0.001 {
                let start = first.time, end = min(duration, last.time + 0.2)
                guard end - start >= duration * 0.78 else { continue }
                var difference: Float = 0, weightTotal: Float = 0
                // Match the actual 200 ms interval, including lower-frame-rate footage.
                for offset in [0.0, 0.1, 0.2] {
                    let a = head.min(by: { abs($0.time - start - offset) < abs($1.time - start - offset) })!.pixels
                    let b = tail.min(by: { abs($0.time - last.time - offset) < abs($1.time - last.time - offset) })!.pixels
                    for p in a.indices {
                        let x = p % 64, y = p / 64
                        let weight: Float = (16..<48).contains(x) && (5..<31).contains(y) ? 4 : 1
                        difference += weight * abs(a[p] - b[p]); weightTotal += weight
                        if offset > 0 {
                            let motionA = a[p] - first.pixels[p], motionB = b[p] - last.pixels[p]
                            difference += weight * 2 * abs(motionA - motionB)
                        }
                    }
                }
                let cost = difference / max(1, weightTotal) + Float((start + duration - end) / duration) * 0.03
                if cost < bestCost { bestCost = cost; best = LoopPlan(start: start, end: end, overlap: 0.2) }
            }
        }
        return best
    }
}
