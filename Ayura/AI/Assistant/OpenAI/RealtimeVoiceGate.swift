import Foundation

/// Lets a sound through to the assistant only when there is a human voice in it.
///
/// To the server's turn detection a cough, a click or a knock is a turn: it cuts the reply off and answers it. After
/// the turn it is too late to take that back, so the sound is judged here first. It is held from its beginning, while
/// `judge` hears it again and again as it grows, and goes out whole, faster than it was spoken, as soon as there is a
/// voice in it. What ends without one becomes silence of the same length. Silence, and everything said once a voice
/// was heard, passes at once. When the judge cannot tell or is late, the sound passes: a word is never lost to doubt.
///
/// PCM16 mono 24 kHz; lengths are those of the sound, not of the clock.
@MainActor
final class RealtimeVoiceGate {
    enum Verdict: Sendable { case voice, noise, unsure }

    private static func bytes(_ seconds: Double) -> Int { Int(seconds * 24_000) * 2 }
    /// Less than this is too little to judge; then again each time this much has come.
    private static let first = bytes(0.24), step = bytes(0.12)
    /// A steady noise is judged less often.
    private static let slowStep = bytes(0.4)
    /// So much quiet ends a sound.
    private static let ending = bytes(0.25)
    /// A longer sound is decided in pieces; the end of each is judged again with the next, for the word it may begin.
    private static let piece = bytes(1.5), overlap = bytes(0.4)
    private static let longest = bytes(3)
    /// Stays open over the pauses between words.
    private static let open = bytes(1.2)

    private let judge: @Sendable (Data) async -> Verdict
    private let send: (Data, Float) -> Void

    private var held: [(data: Data, level: Float, isSound: Bool)] = []
    private var heldBytes = 0
    private var judgedBytes = 0
    private var quietBytes = 0
    private var openBytes = 0
    private var isSteady = false
    private(set) var isJudging = false
    private var generation = 0

    init(judge: @escaping @Sendable (Data) async -> Verdict, send: @escaping (Data, Float) -> Void) {
        self.judge = judge
        self.send = send
    }

    func reset() {
        generation += 1
        isJudging = false
        isSteady = false
        openBytes = 0
        clear()
    }

    /// No more sound will come (the microphone was switched off): what is held may be the end of a sentence.
    func flush() {
        let rest = held
        reset()
        for chunk in rest { send(chunk.data, chunk.level) }
    }

    /// `isSound`: louder than the room.
    func admit(_ data: Data, level: Float, isSound: Bool) {
        if openBytes > 0 {
            openBytes = isSound ? Self.open : openBytes - data.count
            send(data, level)
            return
        }
        if held.isEmpty, !isSound {
            isSteady = false
            send(data, level)
            return
        }
        held.append((data, level, isSound))
        heldBytes += data.count
        quietBytes = isSound ? 0 : quietBytes + data.count
        guard !isJudging else {
            if heldBytes >= Self.longest { letThrough() } // the device is too slow for this
            return
        }
        let ended = quietBytes >= Self.ending
        if ended || heldBytes >= Self.piece {
            decide(ended: ended, last: true)
        } else if heldBytes >= Self.first, heldBytes - judgedBytes >= (isSteady ? Self.slowStep : Self.step) {
            decide(ended: false, last: false)
        }
    }

    private func decide(ended: Bool, last: Bool) {
        let sound = held.reduce(into: Data(capacity: heldBytes)) { $0.append($1.data) }, judge = judge, asked = generation
        isJudging = true
        Task { [weak self] in
            let verdict = await judge(sound)
            guard let self, generation == asked else { return }
            isJudging = false
            judgedBytes = sound.count
            if verdict == .voice || last && verdict == .unsure { letThrough() } else if last { silence(sound.count, ended: ended) }
        }
    }

    private func letThrough() {
        let sound = held
        generation += 1
        isJudging = false
        isSteady = false
        openBytes = Self.open
        clear()
        for chunk in sound { send(chunk.data, chunk.level) }
    }

    private func silence(_ count: Int, ended: Bool) {
        var rest = ended ? count : count - Self.overlap
        while let chunk = held.first, chunk.data.count <= rest {
            held.removeFirst()
            rest -= chunk.data.count
            heldBytes -= chunk.data.count
            send(Data(count: chunk.data.count), 0)
        }
        isSteady = !ended
        judgedBytes = ended ? 0 : heldBytes
        if ended {
            // What came while the last piece was judged starts anew.
            let since = held
            clear()
            for chunk in since { admit(chunk.data, level: chunk.level, isSound: chunk.isSound) }
        }
    }

    private func clear() {
        held.removeAll()
        heldBytes = 0
        judgedBytes = 0
        quietBytes = 0
    }
}
