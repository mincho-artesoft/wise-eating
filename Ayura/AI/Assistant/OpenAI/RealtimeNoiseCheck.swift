import AVFoundation
import Foundation
import SoundAnalysis

/// Tells a cough, a knock, a ringing phone or any other noise from speech, on the device.
///
/// To the server's turn detection such a sound is a turn like any other, and the transcription model then
/// writes words that nobody said: a cough became "El ruido." and was translated and spoken as "The noise".
/// The system's own sound classifier hears the same piece of audio here. It gives a noise a voice of 0.00-0.05
/// and a spoken word 0.3 and more, so what counts is whether there is a voice, not which noise it was. A cough
/// can sound a little like a voice: a sure one is dropped with some of it too.
nonisolated struct RealtimeNoiseCheck {
    /// A longer turn has room for words between the noises.
    static let longestMilliseconds = 10_000
    static let voiceConfidence = 0.12
    static let bodyConfidence = 0.7
    static let clearVoice = 0.5
    static let voiceInBodyNoise = 0.35
    /// Made by a person's mouth, nose or hands close to the microphone.
    static let bodyNoises: Set<String> = [
        "cough", "sneeze", "nose_blowing", "gasp", "burp", "hiccup", "snoring", "slurp", "chewing", "biting", "clapping", "finger_snapping",
    ]
    static let voices: Set<String> = [
        "speech", "whispering", "shout", "yell", "screaming", "singing", "rapping", "babble", "chatter", "children_shouting",
        "crying_sobbing", "battle_cry", "humming",
    ]

    private static let bytesPerMillisecond = 24_000 * 2 / 1_000
    private static let keptBytes = 30_000 * bytesPerMillisecond

    /// The last half a minute of what was sent. The server names a turn by its place in all the audio it was given.
    private var audio = Data()
    private var droppedBytes = 0
    private var startedAt: [String: Int] = [:]

    mutating func reset() { self = RealtimeNoiseCheck() }

    mutating func sent(_ pcm: Data) {
        audio.append(pcm)
        let extra = audio.count - Self.keptBytes
        // Not on every chunk: the rest is moved each time.
        if extra > Self.keptBytes / 4 {
            audio = Data(audio.dropFirst(extra))
            droppedBytes += extra
        }
    }

    mutating func speechStarted(_ itemID: String, milliseconds: Int) {
        if startedAt.count > 50 { startedAt.removeAll() }
        startedAt[itemID] = milliseconds
    }

    /// The sound of a finished turn, when it is short enough to be only a noise.
    mutating func speechStopped(_ itemID: String, milliseconds end: Int) -> Data? {
        guard let start = startedAt.removeValue(forKey: itemID), end > start, end - start <= Self.longestMilliseconds else { return nil }
        let from = start * Self.bytesPerMillisecond - droppedBytes, to = min(end * Self.bytesPerMillisecond - droppedBytes, audio.count)
        guard from >= 0, to > from else { return nil }
        return audio.subdata(in: from..<to)
    }

    /// The highest confidence of each sound over the whole turn decides.
    static func isOnlyNoise(_ sounds: [String: Double]) -> Bool {
        guard !sounds.isEmpty else { return false }
        let voice = voices.map { sounds[$0] ?? 0 }.max() ?? 0
        return voice < voiceConfidence
            || voice < voiceInBodyNoise && bodyNoises.contains { (sounds[$0] ?? 0) >= bodyConfidence }
    }

    /// The same for a sound that may still be going on. `voice` only when it is clear: it is asked again as the sound grows.
    @concurrent static func verdict(in pcm: Data) async -> RealtimeVoiceGate.Verdict {
        let sounds = await sounds(in: pcm)
        if isOnlyNoise(sounds) { return .noise }
        let voice = voices.map { sounds[$0] ?? 0 }.max() ?? 0
        return voice >= clearVoice && bodyNoises.allSatisfy { (sounds[$0] ?? 0) < bodyConfidence } ? .voice : .unsure
    }

    /// PCM16 mono, 24 kHz. Empty when the sound cannot be analysed: then it counts as speech.
    @concurrent static func sounds(in pcm: Data) async -> [String: Double] {
        let window = 1.0, rate = 24_000.0
        let count = pcm.count / 2, wanted = max(count, Int(rate * (window + 0.05)))
        guard count > 0, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(wanted)),
              let samples = buffer.floatChannelData?[0],
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return [:] }
        buffer.frameLength = AVAudioFrameCount(wanted)
        pcm.withUnsafeBytes { raw in
            for i in 0..<wanted {
                samples[i] = i < count ? Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32_768 : 0
            }
        }
        // Far or quiet words are as clear to the classifier as near ones once they are as loud.
        var loudest: Float = 0
        for start in stride(from: 0, to: count, by: 480) {
            let end = min(count, start + 480)
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            loudest = max(loudest, (sum / Float(end - start)).squareRoot())
        }
        if loudest > 0 {
            let gain = min(30, 0.12 / loudest)
            for i in 0..<count { samples[i] = max(-1, min(1, samples[i] * gain)) }
        }
        request.windowDuration = CMTime(seconds: window, preferredTimescale: 48_000)
        request.overlapFactor = 0.5
        let analyzer = SNAudioStreamAnalyzer(format: format), highest = Highest()
        guard (try? analyzer.add(request, withObserver: highest)) != nil else { return [:] }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        return highest.sounds
    }

    private nonisolated final class Highest: NSObject, SNResultsObserving {
        private let lock = NSLock()
        private var found: [String: Double] = [:]
        var sounds: [String: Double] { lock.withLock { found } }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            lock.withLock { for sound in result.classifications { found[sound.identifier] = max(found[sound.identifier] ?? 0, sound.confidence) } }
        }
    }
}
