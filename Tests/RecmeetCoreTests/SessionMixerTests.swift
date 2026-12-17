import XCTest
@testable import RecmeetCore

/// Issue #6: mic recorded at a rate other than 48 kHz (e.g. AirPods in call
/// mode at 24 kHz) came out high-pitched because the mixer copied samples
/// 1:1 into a 48 kHz file. These tests feed synthetic sines at various rates
/// and check the mixed output keeps duration and pitch.
final class SessionMixerTests: XCTestCase {

    func testMicAtNon48kRatesKeepsPitchAndDuration() async throws {
        for rate in [8000, 16000, 22050, 24000, 44100, 48000, 96000] {
            let dir = try tempDir()
            try writeSine(dir.appendingPathComponent("mic_000.wav"), rate: rate, channels: 1, freq: 440, seconds: 2)

            let out = try await SessionMixer.merge(sessionDir: dir, options: .init(micVolume: 1, systemVolume: 1))
            let (h, samples) = try readWAV(out)

            XCTAssertEqual(h.sampleRate, 48000)
            XCTAssertEqual(Double(samples.count / 2) / 48000, 2, accuracy: 0.01, "duration @\(rate) Hz")
            XCTAssertEqual(dominantFreq(left(samples), rate: 48000), 440, accuracy: 5, "pitch @\(rate) Hz")
        }
    }

    func testMicAndSystemAtDifferentRatesStayAligned() async throws {
        let dir = try tempDir()
        // Mic 24 kHz (Bluetooth HFP), system 44.1 kHz (Windows loopback can be anything).
        try writeSine(dir.appendingPathComponent("mic_000.wav"), rate: 24000, channels: 1, freq: 300, seconds: 3)
        try writeSine(dir.appendingPathComponent("system_000.wav"), rate: 44100, channels: 2, freq: 300, seconds: 3)

        let out = try await SessionMixer.merge(sessionDir: dir, options: .init(micVolume: 0.5, systemVolume: 0.5))
        let (_, samples) = try readWAV(out)

        XCTAssertEqual(Double(samples.count / 2) / 48000, 3, accuracy: 0.01)
        // Same-phase sines at half volume each sum back to ~full amplitude
        // only if both streams play at the same speed for the whole file.
        let tail = Array(left(samples).suffix(4800))
        XCTAssertGreaterThan(Int(tail.map { abs(Int32($0)) }.max()!), Int(0.9 * 0.8 * 32767))
        XCTAssertEqual(dominantFreq(left(samples), rate: 48000), 300, accuracy: 5)
    }

    func testChunkRotationIsSeamlessAcrossResampling() async throws {
        let dir = try tempDir()
        try writeSine(dir.appendingPathComponent("mic_000.wav"), rate: 16000, channels: 1, freq: 500, seconds: 1)
        try writeSine(dir.appendingPathComponent("mic_001.wav"), rate: 16000, channels: 1, freq: 500, seconds: 1, startSample: 16000)

        let out = try await SessionMixer.merge(sessionDir: dir, options: .init())
        let (_, samples) = try readWAV(out)
        XCTAssertEqual(Double(samples.count / 2) / 48000, 2, accuracy: 0.01)
        XCTAssertEqual(dominantFreq(left(samples), rate: 48000), 500, accuracy: 5)
    }

    func testQPCAlignmentSkipsInWallClockTime() async throws {
        let dir = try tempDir()
        // Mic at 16 kHz started 0.5 s after system → mixer trims 0.5 s of system.
        try writeSine(dir.appendingPathComponent("mic_000.wav"), rate: 16000, channels: 1, freq: 440, seconds: 2)
        try writeSine(dir.appendingPathComponent("system_000.wav"), rate: 48000, channels: 2, freq: 440, seconds: 2.5)
        try writeMeta(dir, "mic", qpc: 15_000_000)
        try writeMeta(dir, "system", qpc: 10_000_000)

        let out = try await SessionMixer.merge(sessionDir: dir, options: .init())
        let (_, samples) = try readWAV(out)
        XCTAssertEqual(Double(samples.count / 2) / 48000, 2, accuracy: 0.01)

        // System started 0.5 s earlier → its phase lead at 440 Hz is 220 cycles,
        // so after trimming both sines line up and add constructively.
        let mid = Array(left(samples)[48000..<52800])
        XCTAssertGreaterThan(Int(mid.map { abs(Int32($0)) }.max()!), 32000)

        // Mic at 16 kHz started 0.5 s before system → mixer trims 0.5 s of mic.
        let dir2 = try tempDir()
        try writeSine(dir2.appendingPathComponent("mic_000.wav"), rate: 16000, channels: 1, freq: 440, seconds: 2.5)
        try writeSine(dir2.appendingPathComponent("system_000.wav"), rate: 48000, channels: 2, freq: 440, seconds: 2)
        try writeMeta(dir2, "mic", qpc: 10_000_000)
        try writeMeta(dir2, "system", qpc: 15_000_000)
        let (_, s2) = try readWAV(try await SessionMixer.merge(sessionDir: dir2, options: .init()))
        XCTAssertEqual(Double(s2.count / 2) / 48000, 2, accuracy: 0.01)
        let mid2 = Array(left(s2)[48000..<52800])
        XCTAssertGreaterThan(Int(mid2.map { abs(Int32($0)) }.max()!), 32000)
    }

    // MARK: - Helpers

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("recmeet-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    private func writeSine(_ url: URL, rate: Int, channels: Int, freq: Double, seconds: Double, startSample: Int = 0) throws {
        let frames = Int(Double(rate) * seconds)
        var pcm = [Int16](repeating: 0, count: frames * channels)
        for f in 0..<frames {
            let v = Int16(sin(2 * .pi * freq * Double(f + startSample) / Double(rate)) * 0.8 * 32767)
            for c in 0..<channels { pcm[f * channels + c] = v }
        }
        let body = pcm.withUnsafeBytes { Data($0) }
        var data = WAVChunkWriter.makeWAVHeader(dataSize: UInt32(body.count), sampleRate: UInt32(rate),
                                                channels: UInt16(channels), bitsPerSample: 16)
        data.append(body)
        try data.write(to: url)
    }

    private func writeMeta(_ dir: URL, _ prefix: String, qpc: UInt64) throws {
        try Data(#"{"first_qpc_100ns": \#(qpc)}"#.utf8).write(to: dir.appendingPathComponent("\(prefix)_meta.json"))
    }

    private func readWAV(_ url: URL) throws -> (WAVHeader, [Int16]) {
        let r = try WAVChunkReader(urls: [url])
        var buf: [Int16] = []
        let n = try r.read(frameCount: Int(r.header.dataSize / r.header.bytesPerFrame), into: &buf)
        return (r.header, Array(buf.prefix(n * Int(r.header.channels))))
    }

    private func left(_ stereo: [Int16]) -> [Int16] {
        stride(from: 0, to: stereo.count, by: 2).map { stereo[$0] }
    }

    /// Frequency from rising zero crossings — enough for a clean sine.
    private func dominantFreq(_ s: [Int16], rate: Double) -> Double {
        var crossings = 0
        for i in 1..<s.count where s[i - 1] < 0 && s[i] >= 0 { crossings += 1 }
        return Double(crossings) / (Double(s.count) / rate)
    }
}
