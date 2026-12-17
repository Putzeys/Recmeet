import Foundation

/// Streams mic + system chunk WAVs into a single mixed stereo WAV with
/// independent volume per source. Foundation-only — portable to Windows.
/// Memory bounded — safe for hours-long recordings.
public enum SessionMixer {

    public struct Options: Sendable {
        public var micVolume: Float        // 0..1
        public var systemVolume: Float     // 0..1
        public var keepSeparateTracks: Bool
        public var outputName: String

        public init(
            micVolume: Float = 1.0,
            systemVolume: Float = 1.0,
            keepSeparateTracks: Bool = false,
            outputName: String = "mixed.wav"
        ) {
            self.micVolume = micVolume
            self.systemVolume = systemVolume
            self.keepSeparateTracks = keepSeparateTracks
            self.outputName = outputName
        }
    }

    public enum MixError: Error, LocalizedError {
        case noTracks
        public var errorDescription: String? {
            switch self {
            case .noTracks: return "No mic or system chunks were found in the session."
            }
        }
    }

    public static func merge(
        sessionDir: URL,
        options: Options,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try mergeSync(sessionDir: sessionDir, options: options, progress: progress)
        }.value
    }

    // MARK: - Implementation

    private static func mergeSync(
        sessionDir: URL,
        options: Options,
        progress: (@Sendable (Double) -> Void)?
    ) throws -> URL {
        let micURLs = chunks(in: sessionDir, prefix: "mic")
        let sysURLs = chunks(in: sessionDir, prefix: "system")
        guard !micURLs.isEmpty || !sysURLs.isEmpty else { throw MixError.noTracks }

        let outURL = sessionDir.appendingPathComponent(options.outputName)
        let outWriter = try SingleWAVWriter(url: outURL, sampleRate: 48000, channels: 2)

        // Each source may be at any rate (Bluetooth mic at 16/24 kHz, WASAPI
        // loopback at 44.1 kHz…). Resample both to the 48 kHz output, or the
        // slower one plays back sped up and high-pitched (issue #6).
        let micReader = micURLs.isEmpty ? nil : try Resampler(WAVChunkReader(urls: micURLs), to: 48000)
        let sysReader = sysURLs.isEmpty ? nil : try Resampler(WAVChunkReader(urls: sysURLs), to: 48000)

        let totalFrames = max(
            (try? micReader?.totalFrames()) ?? 0,
            (try? sysReader?.totalFrames()) ?? 0
        )

        let bufFrames = 8192
        var micBuf: [Int16] = []
        var sysBuf: [Int16] = []
        var processed: Int64 = 0
        var lastReportedPct: Double = -1

        let micChannels = micReader?.channels ?? 1
        let sysChannels = sysReader?.channels ?? 2

        // Cross-platform start-time alignment from QPC sidecars (written by
        // the Windows recorders). The recorder writes <prefix>_meta.json
        // with first_qpc_100ns; we compute how many frames to skip from the
        // stream that started earlier so frame 0 of the mix corresponds to
        // the same wall-clock instant in both inputs. Readers are already at
        // 48 kHz, so skipping 48 kHz frames is correct whatever the source rate.
        var micSkipFrames = 0
        var sysSkipFrames = 0
        if let micQPC = readFirstQPC(in: sessionDir, prefix: "mic"),
           let sysQPC = readFirstQPC(in: sessionDir, prefix: "system"),
           micQPC > 0, sysQPC > 0 {
            let qpcDelta = Int64(bitPattern: micQPC) - Int64(bitPattern: sysQPC)
            // QPC is in 100-ns units. delta_seconds = qpcDelta / 1e7.
            // frames_at_48k = delta_seconds * 48000.
            let framesAt48k = Int(Double(qpcDelta) / 10_000_000.0 * 48000.0)
            if framesAt48k > 0 {
                // Mic started LATER than system → trim system head.
                sysSkipFrames = framesAt48k
            } else if framesAt48k < 0 {
                // System started LATER than mic → trim mic head.
                micSkipFrames = -framesAt48k
            }
        }
        if micSkipFrames > 0 { _ = try micReader?.read(frameCount: micSkipFrames, into: &micBuf) }
        if sysSkipFrames > 0 { _ = try sysReader?.read(frameCount: sysSkipFrames, into: &sysBuf) }

        while true {
            let micRead = try micReader?.read(frameCount: bufFrames, into: &micBuf) ?? 0
            let sysRead = try sysReader?.read(frameCount: bufFrames, into: &sysBuf) ?? 0
            let frames = max(micRead, sysRead)
            if frames == 0 { break }

            let outData = mixToInt16Stereo(
                frames: frames,
                mic: micBuf, micFrames: micRead, micChannels: micChannels, micVolume: options.micVolume,
                sys: sysBuf, sysFrames: sysRead, sysChannels: sysChannels, sysVolume: options.systemVolume
            )
            try outWriter.write(outData)

            processed += Int64(frames)
            if let progress, totalFrames > 0 {
                let pct = Double(processed) / Double(totalFrames)
                if pct - lastReportedPct >= 0.01 {
                    lastReportedPct = pct
                    progress(min(1, pct))
                }
            }
        }

        try outWriter.close()
        progress?(1.0)
        micReader?.close()
        sysReader?.close()

        if !options.keepSeparateTracks {
            for u in micURLs + sysURLs {
                try? FileManager.default.removeItem(at: u)
            }
        }
        return outURL
    }

    private static func mixToInt16Stereo(
        frames: Int,
        mic: [Int16], micFrames: Int, micChannels: Int, micVolume: Float,
        sys: [Int16], sysFrames: Int, sysChannels: Int, sysVolume: Float
    ) -> Data {
        let scale: Float = 1.0 / 32768.0
        var data = Data(count: frames * 2 * 2)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let dst = raw.bindMemory(to: Int16.self).baseAddress!
            for f in 0..<frames {
                var l: Float = 0
                var r: Float = 0
                if f < micFrames {
                    let m = Float(mic[f * micChannels]) * scale
                    let v = m * micVolume
                    l += v; r += v
                }
                if f < sysFrames {
                    let sL = Float(sys[f * sysChannels]) * scale
                    let sR = sysChannels >= 2 ? Float(sys[f * sysChannels + 1]) * scale : sL
                    l += sL * sysVolume
                    r += sR * sysVolume
                }
                l = max(-1, min(1, l))
                r = max(-1, min(1, r))
                dst[f * 2]     = Int16(l * 32767)
                dst[f * 2 + 1] = Int16(r * 32767)
            }
        }
        return data
    }

    private static func readFirstQPC(in dir: URL, prefix: String) -> UInt64? {
        let url = dir.appendingPathComponent("\(prefix)_meta.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let qpc = json["first_qpc_100ns"] as? UInt64 else {
            return nil
        }
        return qpc
    }

    private static func chunks(in dir: URL, prefix: String) -> [URL] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return files
            .filter { $0.lastPathComponent.hasPrefix(prefix + "_") && $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// Streams frames from a `WAVChunkReader` converted to `outRate` by linear
/// interpolation. Position is computed from an integer output counter, so
/// there is no drift over hours-long recordings.
/// ponytail: linear interpolation, no anti-alias filter. Fine for speech;
/// swap for a windowed-sinc if >48 kHz sources with HF content ever matter.
final class Resampler {
    let reader: WAVChunkReader
    let channels: Int
    private let step: Double          // source frames per output frame
    private var src: [Int16] = []     // buffered interleaved source frames
    private var srcStart: Int64 = 0   // absolute source frame index of src[0]
    private var outIndex: Int64 = 0
    private var eof = false
    private var tmp: [Int16] = []

    init(_ reader: WAVChunkReader, to outRate: Double) {
        self.reader = reader
        self.channels = Int(reader.header.channels)
        let inRate = Double(reader.header.sampleRate)
        self.step = inRate > 0 ? inRate / outRate : 1
    }

    func totalFrames() throws -> Int64 {
        Int64((Double(try reader.totalFrames()) / step).rounded())
    }

    func read(frameCount: Int, into out: inout [Int16]) throws -> Int {
        if step == 1 { return try reader.read(frameCount: frameCount, into: &out) }
        if out.count < frameCount * channels {
            out = [Int16](repeating: 0, count: frameCount * channels)
        }
        var produced = 0
        while produced < frameCount {
            let pos = Double(outIndex) * step
            let i0 = Int64(pos)
            let buffered = srcStart + Int64(src.count / channels)
            if i0 + 1 >= buffered && !eof {
                // Drop consumed frames, keep i0 onward, pull more.
                let drop = Int(min(i0, buffered) - srcStart) * channels
                src.removeFirst(drop)
                srcStart = min(i0, buffered)
                let got = try reader.read(frameCount: 8192, into: &tmp)
                if got == 0 { eof = true } else { src.append(contentsOf: tmp[0..<(got * channels)]) }
                continue
            }
            if i0 >= buffered { break }
            let a = Int(i0 - srcStart)
            let b = min(a + 1, src.count / channels - 1)
            let frac = Float(pos - Double(i0))
            for c in 0..<channels {
                let s0 = Float(src[a * channels + c])
                let s1 = Float(src[b * channels + c])
                out[produced * channels + c] = Int16(s0 + (s1 - s0) * frac)
            }
            produced += 1
            outIndex += 1
        }
        return produced
    }

    func close() { reader.close() }
}

/// Single-file 16-bit PCM WAV writer (Foundation only).
final class SingleWAVWriter {
    private let url: URL
    private let handle: FileHandle
    private var dataBytes: UInt32 = 0

    init(url: URL, sampleRate: UInt32, channels: UInt16) throws {
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        self.url = url
        self.handle = try FileHandle(forWritingTo: url)
        let header = WAVChunkWriter.makeWAVHeader(
            dataSize: 0,
            sampleRate: sampleRate,
            channels: channels,
            bitsPerSample: 16
        )
        try handle.write(contentsOf: header)
    }

    func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        dataBytes &+= UInt32(data.count)
    }

    func close() throws {
        try handle.close()
        let fh = try FileHandle(forUpdating: url)
        let riffSize = UInt32(36) &+ dataBytes
        try fh.seek(toOffset: 4)
        try fh.write(contentsOf: withUnsafeBytes(of: riffSize.littleEndian) { Data($0) })
        try fh.seek(toOffset: 40)
        try fh.write(contentsOf: withUnsafeBytes(of: dataBytes.littleEndian) { Data($0) })
        try fh.close()
    }
}
