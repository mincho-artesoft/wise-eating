import Accelerate
import Foundation
import QuartzCore

/// Takes the app's own voice out of the microphone.
///
/// On a loudspeaker the microphone hears the reply, the server takes it for a question, and the app answers itself.
/// A level cannot tell that from a quiet or distant person, so nothing here is judged by loudness alone. The app knows
/// what it is playing and when: the filter learns how late and how loud that comes back, per frequency band, and what
/// it explains is replaced by silence. As soon as there is more in the microphone than the reply can account for,
/// someone is speaking, and the sound goes through with the start of the word. With headphones nothing comes back,
/// nothing is taken away.
nonisolated final class RealtimeOwnVoiceFilter: @unchecked Sendable {
    static let shared = RealtimeOwnVoiceFilter()
    /// Where Apple's echo canceller has been over the sound little comes back, and the first word can already be judged.
    static let cancelledGain: Float = -18

    static let sampleRate = 24_000.0
    static let hop = 240 // 10 ms
    private static let fftSize = 512, window = 480
    private static let bandEdges: [Double] = [200, 320, 450, 600, 800, 1_050, 1_350, 1_750, 2_250, 2_900, 3_700, 4_800, 6_500]
    private static let bands = bandEdges.count - 1
    private static let silence: Float = -100
    /// Played sound this quiet (dB in a band) does not count as playing.
    private static let audible: Float = -62
    /// The way from the player to the microphone: output buffer, a wireless speaker, the room, input buffer.
    private static let longestLag = 70
    /// The room keeps sounding after the voice stops.
    private static let tailFrames = 35
    private static let decay: Float = 0.6 // dB per frame
    private static let margin: Float = 9
    /// The microphone cannot hear the reply much louder than it is played.
    private static let loudestGain: Float = 10
    private static let speechBands = 3
    private static let learningFrames = 70
    private static let holdFrames = 60
    /// Real sound kept while the reply is being taken out, sent when a person turns out to be speaking.
    /// Of that, what goes ahead of a word: more would bring the reply along.
    private static let leadInBytes = Int(sampleRate * 2 * 0.35)
    private static let heldFrames = 90
    private static let heldBytes = Int(sampleRate * 2 * 0.9)

    private struct Heard { let index: Int; let levels: [Float]; var echo: [Float] }

    private let lock = NSLock()
    private let bins: [Range<Int>]
    private let hann: [Float]
    private let fft: FFTSetup

    // What is played, by 10 ms of the host clock.
    private var played: [Int: [Float]] = [:]
    private var playedLoudness: [Int: Float] = [:]
    private var playedPending: [Float] = []
    private var playedPrevious = [Float](repeating: 0, count: RealtimeOwnVoiceFilter.window - RealtimeOwnVoiceFilter.hop)
    private var playedEnd = -1.0
    private var firstPlayedIndex = 0
    private var lastPlayedIndex = Int.min / 2

    // The microphone.
    private var heardPending: [Float] = []
    private var heardPrevious = [Float](repeating: 0, count: RealtimeOwnVoiceFilter.window - RealtimeOwnVoiceFilter.hop)
    private var heardEnd = -1.0
    private var history: [Heard] = []
    private var floor = [Float](repeating: 0, count: RealtimeOwnVoiceFilter.bands)
    private var floorKnown = false
    private let quiet = [Float](repeating: RealtimeOwnVoiceFilter.silence, count: RealtimeOwnVoiceFilter.bands)
    private var echo = [Float](repeating: RealtimeOwnVoiceFilter.silence, count: RealtimeOwnVoiceFilter.bands)

    // What was learned about the way back. Kept from one reply to the next.
    private(set) var lag: Int?
    private var gain: [Float]?
    private var expectedGain: Float?
    private var learnedFrames = 0
    private var justLearned = false

    private var excess: [Bool] = []
    private var speakingUntil = Int.min / 2
    private var held: [Data] = []
    private var heldCount = 0
    private var owedBytes = 0

    /// `expectedGain`: how loud the reply comes back, in dB, until it has been heard. nil when nothing is known.
    init(expectedGain: Float? = nil) {
        self.expectedGain = expectedGain
        gain = expectedGain.map { [Float](repeating: $0, count: Self.bands) }
        bins = zip(Self.bandEdges, Self.bandEdges.dropFirst()).map { low, high in
            let from = Int((low / Self.sampleRate * Double(Self.fftSize)).rounded(.up))
            return from..<max(from + 1, Int((high / Self.sampleRate * Double(Self.fftSize)).rounded(.up)))
        }
        hann = (0..<Self.window).map { 0.5 - 0.5 * cos(2 * .pi * Float($0) / Float(Self.window)) }
        fft = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    /// Another speaker or microphone: the way back has to be learned again. What is played stays known: the rest of
    /// the reply was handed to the player before the change and still comes out of the new speaker.
    func reset(expectedGain: Float? = nil) {
        lock.withLock {
            self.expectedGain = expectedGain
            heardPending.removeAll(); heardEnd = -1; history.removeAll(); floorKnown = false
            echo = [Float](repeating: Self.silence, count: Self.bands)
            lag = nil; gain = expectedGain.map { [Float](repeating: $0, count: Self.bands) }; learnedFrames = 0
            excess.removeAll(); speakingUntil = Int.min / 2; held.removeAll(); heldCount = 0; owedBytes = 0
        }
    }

    /// PCM16 mono 24 kHz handed to the player, and the host time in seconds at which it starts to play.
    func willPlay(_ pcm: Data, at start: Double) {
        let samples = Self.floats(pcm)
        guard !samples.isEmpty else { return }
        lock.withLock {
            if abs(start - playedEnd) > 0.005 {
                playedPending.removeAll()
                playedPrevious = [Float](repeating: 0, count: playedPrevious.count)
                playedEnd = start
            }
            playedPending += samples
            var time = playedEnd - Double(playedPending.count - samples.count) / Self.sampleRate
            playedEnd += Double(samples.count) / Self.sampleRate
            var used = 0
            while playedPending.count - used >= Self.hop {
                let frame = Array(playedPending[used..<used + Self.hop])
                let levels = levels(of: frame, previous: &playedPrevious)
                let index = Int((time * 100).rounded())
                if played.isEmpty { firstPlayedIndex = index }
                played[index] = levels
                playedLoudness[index] = Self.loudness(levels)
                if levels.contains(where: { $0 > Self.audible }) { lastPlayedIndex = max(lastPlayedIndex, index) }
                used += Self.hop
                time += Double(Self.hop) / Self.sampleRate
            }
            playedPending.removeFirst(used)
        }
    }

    /// The player was cut off: what had not sounded yet never will.
    func stopped(at now: Double) {
        lock.withLock {
            let index = Int((now * 100).rounded())
            played = played.filter { $0.key <= index }
            playedLoudness = playedLoudness.filter { $0.key <= index }
            lastPlayedIndex = min(lastPlayedIndex, index)
            playedPending.removeAll()
            playedEnd = -1
        }
    }

    /// The microphone sound to use instead of `pcm`, captured from host time `start` on. The result is as long as
    /// `pcm` over time: what is added ahead of a word is taken from the silence that follows.
    func filter(_ pcm: Data, at start: Double) -> Data {
        lock.withLock {
            let samples = Self.floats(pcm)
            guard !samples.isEmpty else { return pcm }
            if abs(start - heardEnd) > 0.05 {
                heardPending.removeAll()
                heardEnd = start
            }
            heardPending += samples
            var time = heardEnd - Double(heardPending.count - samples.count) / Self.sampleRate
            heardEnd += Double(samples.count) / Self.sampleRate
            // Follow the clock of the microphone, a little at a time.
            heardEnd += (start + Double(samples.count) / Self.sampleRate - heardEnd) * 0.02
            var used = 0
            var index = Int((time * 100).rounded())
            while heardPending.count - used >= Self.hop {
                let frame = Array(heardPending[used..<used + Self.hop])
                index = Int((time * 100).rounded())
                hear(levels(of: frame, previous: &heardPrevious), at: index)
                used += Self.hop
                time += Double(Self.hop) / Self.sampleRate
            }
            heardPending.removeFirst(used)
            forget(before: index)
            return output(pcm, at: index)
        }
    }

    // MARK: - Deciding

    private func isReplyAudible(at index: Int) -> Bool {
        // Not counting what is scheduled for later.
        guard index >= firstPlayedIndex else { return false }
        return index <= lastPlayedIndex + (lag ?? Self.longestLag / 2) + Self.tailFrames
    }

    private func output(_ pcm: Data, at index: Int) -> Data {
        guard isReplyAudible(at: index) else {
            // Someone who began as the reply ended keeps the start of the sentence: the reply itself is already over there.
            let late = excess.suffix(Self.tailFrames).contains(true) ? latestHeld() : []
            excess.removeAll()
            learnedFrames = 0
            return release(late, then: pcm)
        }
        // Before the way back is known, all that is held may be a person; after that only the last of it.
        if index <= speakingUntil { return release(gain == nil || justLearned ? held : latestHeld(), then: pcm) }
        held.append(pcm)
        heldCount += pcm.count
        while heldCount > Self.heldBytes, held.count > 1 { heldCount -= held.removeFirst().count }
        let kept = max(0, pcm.count - owedBytes)
        owedBytes -= pcm.count - kept
        return Data(count: kept)
    }

    private func latestHeld() -> [Data] {
        var latest: [Data] = [], length = 0
        for chunk in held.reversed() where length < Self.leadInBytes { latest.insert(chunk, at: 0); length += chunk.count }
        return latest
    }

    private func release(_ earlier: [Data], then pcm: Data) -> Data {
        // The newest of what is held was already answered with silence, so it is extra; it is paid back later.
        let extra = earlier.reduce(0) { $0 + $1.count }
        held.removeAll()
        heldCount = 0
        justLearned = false
        guard extra > 0 else { return pcm }
        owedBytes += extra
        return earlier.reduce(into: Data(capacity: extra + pcm.count)) { $0.append($1) } + pcm
    }

    private func hear(_ levels: [Float], at index: Int) {
        guard isReplyAudible(at: index) else {
            learnFloor(levels)
            echo = [Float](repeating: Self.silence, count: Self.bands)
            history.removeAll(keepingCapacity: true)
            return
        }
        // What of the reply can be sounding now: around the learned delay, or anywhere it could be.
        echo = expected(at: index, after: echo)
        history.append(Heard(index: index, levels: levels, echo: echo))
        if history.count > 200 { history.removeFirst(history.count - 200) }
        if index % 10 == 0 { findLag(at: index) }

        let isPlaying = echo.contains { $0 > Self.audible }
        guard isPlaying else { return }
        let ratio = (0..<Self.bands).map { echo[$0] > Self.audible ? levels[$0] - echo[$0] : .nan }

        guard let gain else {
            // Nothing is known about the way back yet. Take it from the first words, unless they are not in there.
            learnedFrames += 1
            guard learnedFrames >= Self.learningFrames, index % 5 == 0 else { return }
            if isLoud(frames: 20) {
                let likeness = likeness(frames: min(learnedFrames, 100))
                if lag != nil, likeness > 0.45 {
                    learnGain(frames: learnedFrames)
                    // Someone may have been speaking over it all along.
                    let over = history.suffix(Self.heldFrames).map { isMore($0.levels, than: $0.echo) }
                    if over.indices.dropLast(9).contains(where: { over[$0..<$0 + 10].filter { $0 }.count >= 6 }) {
                        speakingUntil = index + Self.holdFrames
                        justLearned = true
                    }
                } else if likeness < 0.45 {
                    speakingUntil = index + Self.holdFrames
                }
            }
            if learnedFrames > 150 {
                if isLoud(frames: 150) { learnedFrames = 100 } else { learnGain(frames: 150) } // headphones: nothing comes back
            }
            return
        }

        judge(levels, echo, at: index)
        if index > speakingUntil {
            var next = self.gain ?? gain // `judge` may just have learned it anew
            for b in 0..<Self.bands where ratio[b].isFinite { next[b] = min(Self.loudestGain, next[b] + (ratio[b] > next[b] ? 0.45 : -0.05)) }
            self.gain = next
        }
    }

    /// Is there more in the microphone than the reply explains, for long enough to be a word?
    private func judge(_ levels: [Float], _ echo: [Float], at index: Int) {
        excess.append(isMore(levels, than: echo))
        if excess.count > 40 { excess.removeFirst() }

        if excess.suffix(10).filter({ $0 }).count >= 6 {
            // Once someone is speaking it takes longer to say that nobody is.
            let frames = index > speakingUntil ? 40 : 70
            let playing = history.suffix(frames).filter { $0.echo.contains { $0 > Self.audible + 10 } }.count
            if playing * 4 >= frames * 3, likeness(frames: frames) > 0.7 {
                // Only the reply, but louder: the volume was turned up.
                learnGain(frames: 40)
                excess.removeAll()
                speakingUntil = Int.min / 2
            } else {
                speakingUntil = index + Self.holdFrames
            }
        }
    }

    private func isMore(_ levels: [Float], than echo: [Float]) -> Bool {
        guard let gain else { return false }
        return (0..<Self.bands).filter { levels[$0] > max(echo[$0] + gain[$0], floor[$0]) + Self.margin }.count >= Self.speechBands
    }

    private func expected(at index: Int, after echo: [Float]) -> [Float] {
        let range = lag.map { index - $0 - 3...index - $0 + 2 } ?? index - Self.longestLag...index
        var direct = quiet
        for i in range { if let frame = played[i] { vDSP.maximum(direct, frame, result: &direct) } }
        return (0..<Self.bands).map { max(direct[$0], echo[$0] - Self.decay) }
    }

    /// The delay became known, or changed: what was expected so far is worked out again.
    private func setLag(_ value: Int) {
        lag = value
        var echo = quiet
        for i in history.indices {
            echo = expected(at: history[i].index, after: echo)
            history[i].echo = echo
        }
        self.echo = echo
    }

    private func learnGain(frames: Int) {
        gain = (0..<Self.bands).map { b in
            let seen = history.suffix(frames).filter { $0.echo[b] > Self.audible }.map { $0.levels[b] - $0.echo[b] }.sorted()
            return seen.isEmpty ? -20 : min(Self.loudestGain, seen[seen.count / 2] + 6)
        }
        learnedFrames = 0
    }

    private func learnFloor(_ levels: [Float]) {
        guard levels.contains(where: { $0 > Self.silence + 1 }) else { return } // a muted input says nothing
        guard floorKnown else { floor = levels; floorKnown = true; return }
        for b in 0..<Self.bands { floor[b] += levels[b] < floor[b] ? (levels[b] - floor[b]) * 0.1 : 0.03 }
    }

    private func isLoud(frames: Int) -> Bool {
        let recent = history.suffix(frames)
        let loud = recent.filter { frame in (0..<Self.bands).filter { frame.levels[$0] > floor[$0] + 10 }.count >= Self.speechBands }
        return loud.count * 2 >= recent.count
    }

    /// How much the microphone follows the reply, over the bands and over time: near 1 for the reply alone, near 0 for a person.
    private func likeness(frames: Int) -> Float {
        let recent = Array(history.suffix(frames))
        guard recent.count >= 20 else { return 1 }
        guard lag == nil else { return likeness(recent, to: recent.map(\.echo)) }
        // The delay is not known yet: the best of all it could be.
        var best: Float = 0, found = 0
        for candidate in 0...Self.longestLag {
            let value = likeness(recent, to: recent.map { played[$0.index - candidate] ?? quiet })
            if value > best { best = value; found = candidate }
        }
        if best > 0.6, recent.count >= 60 { setLag(found) }
        return best
    }

    private func likeness(_ recent: [Heard], to reply: [[Float]]) -> Float {
        var both: Float = 0, own: Float = 0, other: Float = 0
        for b in 0..<Self.bands {
            // Below the room's own noise nothing of the reply can be seen.
            let x = recent.map { max($0.levels[b], floor[b]) }, y = reply.map { max($0[b], Self.audible) }
            let mx = vDSP.mean(x), my = vDSP.mean(y)
            for (p, q) in zip(x, y) {
                both += (p - mx) * (q - my); own += (p - mx) * (p - mx); other += (q - my) * (q - my)
            }
        }
        return own > 0 && other > 0 ? both / (own * other).squareRoot() : 0
    }

    private func findLag(at index: Int) {
        let recent = Array(history.suffix(150))
        guard recent.count >= Self.learningFrames else { return }
        let x = recent.map { Self.loudness($0.levels) }
        let mx = vDSP.mean(x)
        var best: (lag: Int, value: Float) = (0, 0), current: Float = 0
        for candidate in 0...Self.longestLag {
            let y = recent.map { playedLoudness[$0.index - candidate] ?? Self.silence }.map { max($0, Self.audible) }
            let my = vDSP.mean(y)
            var both: Float = 0, own: Float = 0, other: Float = 0
            for (p, q) in zip(x, y) { both += (p - mx) * (q - my); own += (p - mx) * (p - mx); other += (q - my) * (q - my) }
            let value = own > 0 && other > 0 ? both / (own * other).squareRoot() : 0
            if value > best.value { best = (candidate, value) }
            if candidate == lag { current = value }
        }
        guard best.lag != lag, lag == nil ? best.value > 0.5 : best.value > max(0.6, current + 0.15) else { return }
        // Two voices can rise and fall together for a while; over all bands they do not.
        let value = likeness(recent, to: recent.map { played[$0.index - best.lag] ?? quiet })
        if value > (recent.count >= 120 ? 0.45 : 0.6) { setLag(best.lag) }
    }

    private func forget(before index: Int) {
        guard played.count > 1_000, index % 50 < 10 else { return }
        played = played.filter { $0.key > index - 300 }
        playedLoudness = playedLoudness.filter { $0.key > index - 300 }
    }

    // MARK: - Sound

    /// The host clock in seconds, the one the audio callbacks are stamped with.
    static var now: Double { CACurrentMediaTime() }

    /// The converter's 0–1 scale (RMS × 6).
    static func level(_ pcm: Data) -> Float {
        let samples = floats(pcm)
        return samples.isEmpty ? 0 : min(1, vDSP.rootMeanSquare(samples) * 6)
    }

    private static func floats(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32_768 }
        }
    }

    private static func loudness(_ levels: [Float]) -> Float { vDSP.mean(levels.map { max($0, -80) }) }

    /// dB in each band of the last 20 ms.
    private func levels(of frame: [Float], previous: inout [Float]) -> [Float] {
        var input = [Float](repeating: 0, count: Self.fftSize)
        vDSP.multiply(previous + frame, hann, result: &input[0..<Self.window])
        previous = Array((previous + frame).suffix(Self.window - Self.hop))
        var real = [Float](repeating: 0, count: Self.fftSize / 2), imaginary = real, power = real
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                input.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(Self.fftSize / 2)) }
                vDSP_fft_zrip(fft, &split, 1, 9, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(Self.fftSize / 2))
            }
        }
        // 0 dB is a full-scale tone.
        let scale = 1 / Float(Self.window * Self.window / 4)
        return bins.map { max(Self.silence, 10 * log10(max(power[$0].reduce(0, +) * scale, 1e-10))) }
    }
}
