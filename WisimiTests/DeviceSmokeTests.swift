import AVFoundation
import Foundation
import Testing
@testable import Wisimi
import WisimiCore

extension Tag {
    @Tag static var deviceSmoke: Self
}

@Suite("Real Device Hardware Smoke")
struct DeviceSmokeTests {
    @Test(.tags(.deviceSmoke))
    func sileroVADRealAudioFileStreamingSmoke() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-device-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audioURL = root.appendingPathComponent("smoke.caf")
        let sampleRate = 16_000.0
        let durationSeconds = 10.5
        let totalFrames = AVAudioFrameCount(sampleRate * durationSeconds)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames),
              let channel = buffer.floatChannelData?[0] else {
            Issue.record("Failed to allocate PCM buffer for device smoke test")
            return
        }
        buffer.frameLength = totalFrames

        // Synthesize 2s silence -> 4s voiced-like harmonic tone -> 4.5s silence
        for frame in 0..<Int(totalFrames) {
            let t = Double(frame) / sampleRate
            if t >= 2.0, t <= 6.0 {
                channel[frame] = Float(0.25 * sin(2.0 * .pi * 180.0 * t) + 0.15 * sin(2.0 * .pi * 360.0 * t))
            } else {
                channel[frame] = 0
            }
        }
        let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
        try file.write(from: buffer)

        let result = try await SileroVADEngine.detectSpeechIntervals(from: audioURL)
        #expect(result.duration >= 10.0)
        #expect(result.intervals.allSatisfy { $0.start >= 0 && $0.end <= result.duration + 0.1 && $0.end > $0.start })
    }
}
