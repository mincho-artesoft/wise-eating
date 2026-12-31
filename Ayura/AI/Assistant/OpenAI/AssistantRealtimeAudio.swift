import AVFoundation
import Foundation

/// Microphone in and speech out for the Realtime voice session, on one
/// AVAudioEngine with voice processing (echo cancellation), as in GPT Realtime
/// Assistant's `RealtimeDuplexAudioEngine`. Audio is PCM16 mono at 24 kHz.
@MainActor
final class AssistantRealtimeAudio {
    enum AudioError: LocalizedError {
        case microphoneUnavailable
        var errorDescription: String? { String(localized: "The microphone is not available.") }
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: false)!
    private var tapInstalled = false
    /// Where the queued reply ends, in frames of the player: what it plays is taken out of the microphone.
    private var playbackEnd: Int64 = 0
    private let ownVoice = RealtimeOwnVoiceFilter()
    private var observers: [NSObjectProtocol] = []
    /// Called when the system interrupts audio (a call, Siri) and when it ends.
    var onInterruption: ((Bool) -> Void)?

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
    }

    func start(onAudio: @escaping @Sendable (Data) -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
        try session.setPreferredSampleRate(48_000)
        try? session.setPreferredInputNumberOfChannels(1)
        try session.setActive(true)

        let input = engine.inputNode
        if !input.isVoiceProcessingEnabled {
            try input.setVoiceProcessingEnabled(true)
        }
        input.isVoiceProcessingAGCEnabled = true
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioError.microphoneUnavailable }
        input.removeTap(onBus: 0)
        ownVoice.reset(expectedGain: Self.expectedOwnVoiceGain)
        input.installTap(onBus: 0, bufferSize: 2_400, format: format, block: Self.tap(ownVoice, onAudio))
        tapInstalled = true

        engine.prepare()
        try engine.start()
        player.play()
        observe()
    }

    func stop() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        player.stop()
        playbackEnd = 0
        ownVoice.stopped(at: RealtimeOwnVoiceFilter.now)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Plays one `response.output_audio.delta` chunk.
    func play(pcm16 data: Data) {
        let frames = AVAudioFrameCount(data.count / MemoryLayout<Int16>.size)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        data.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: Int16.self).baseAddress, let dst = buffer.int16ChannelData?.pointee else { return }
            dst.update(from: src, count: Int(frames))
        }
        if engine.isRunning, !player.isPlaying { player.play() }
        let now = playbackPosition()
        let start = max(playbackEnd, now.frame)
        playbackEnd = start + Int64(frames)
        ownVoice.willPlay(data, at: now.host + Double(start - now.frame) / RealtimeOwnVoiceFilter.sampleRate)
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    /// Barge-in: the person started speaking, so the queued reply is dropped.
    func flushPlayback() {
        player.stop()
        playbackEnd = 0
        ownVoice.stopped(at: RealtimeOwnVoiceFilter.now)
        if engine.isRunning { player.play() }
    }

    private func playbackPosition() -> (frame: Int64, host: Double) {
        guard let render = player.lastRenderTime, render.isHostTimeValid,
              let time = player.playerTime(forNodeTime: render), time.sampleRate > 0 else { return (0, RealtimeOwnVoiceFilter.now) }
        return (max(0, Int64(Double(time.sampleTime) * RealtimeOwnVoiceFilter.sampleRate / time.sampleRate)), AVAudioTime.seconds(forHostTime: render.hostTime))
    }

    /// Echo cancellation has been over the sound of the phone's own loudspeaker. Of any other output it is not known
    /// how loud the reply comes back, or whether it does.
    nonisolated private static var expectedOwnVoiceGain: Float? {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
            ? RealtimeOwnVoiceFilter.cancelledGain : nil
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = raw == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated { self?.onInterruption?(began) }
        })
        let ownVoice = ownVoice
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { _ in
            ownVoice.reset(expectedGain: Self.expectedOwnVoiceGain)
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onInterruption?(true) }
        })
    }

    nonisolated private static func tap(_ ownVoice: RealtimeOwnVoiceFilter, _ onAudio: @escaping @Sendable (Data) -> Void) -> AVAudioNodeTapBlock {
        let converter = PCM16Converter()
        return { buffer, when in
            guard let data = converter.convert(buffer) else { return }
            let captured = when.isHostTimeValid
                ? AVAudioTime.seconds(forHostTime: when.hostTime)
                : RealtimeOwnVoiceFilter.now - Double(buffer.frameLength) / buffer.format.sampleRate
            let cleaned = ownVoice.filter(data, at: captured)
            if !cleaned.isEmpty { onAudio(cleaned) }
        }
    }
}

/// Any input format to PCM16 mono 24 kHz (from `RealtimePCM16AudioConverter`). One for the whole recording:
/// a new converter for every buffer loses the samples it still holds, which shortens the sound and raises its pitch.
nonisolated final class PCM16Converter: @unchecked Sendable {
    private let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: output) }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * output.sampleRate / buffer.format.sampleRate) + 32
        guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        var provided = false
        var error: NSError?
        converter.convert(to: result, error: &error) { _, status in
            if provided { status.pointee = .noDataNow; return nil }
            provided = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = result.int16ChannelData?.pointee, result.frameLength > 0 else { return nil }
        return Data(bytes: channel, count: Int(result.frameLength) * MemoryLayout<Int16>.size)
    }
}
