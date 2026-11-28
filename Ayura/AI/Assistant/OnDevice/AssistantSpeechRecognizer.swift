import AVFoundation
import Foundation
import os
import Speech

/// Apple's speech recognition in the app's language, on the device when the
/// language supports it. Text only; the audio is not kept.
///
/// It keeps listening until the person taps stop or has said something and
/// paused: silence before the first word, or a recognition hiccup, does not
/// end it.
@MainActor
final class AssistantSpeechRecognizer: ObservableObject {
    enum State: Equatable {
        case idle, listening, denied, unavailable
        /// Recognition stopped with a reason the person should see.
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var transcript: String = ""

    private static let log = Logger(subsystem: "AyurvedaAsanaYoga.Arte-Soft", category: "AssistantSpeech")
    /// How long it waits for the first word before giving up.
    private static let maxSilentSeconds: TimeInterval = 30

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var onDevice = true
    private var startedAt = Date()
    /// Text from earlier recognition tasks of this same listening turn.
    private var committed = ""
    /// Bumped on every new task so late callbacks of an old one are ignored.
    private var generation = 0

    /// The language the app's interface is shown in.
    static var appLocale: Locale {
        let id = Bundle.main.preferredLocalizations.first ?? Locale.current.identifier
        return Locale(identifier: id)
    }

    func start() async {
        transcript = ""
        committed = ""
        guard await Self.authorize() else { state = .denied; return }
        let recognizer = SFSpeechRecognizer(locale: Self.appLocale) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            Self.log.error("recognizer unavailable for \(Self.appLocale.identifier, privacy: .public)")
            state = .unavailable
            return
        }
        self.recognizer = recognizer
        onDevice = recognizer.supportsOnDeviceRecognition

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker, .allowBluetooth])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            Self.log.error("audio session: \(error.localizedDescription, privacy: .public)")
            stop()
            state = .failed(String(localized: "The microphone could not be started. Close other apps that use it and try again."))
            return
        }
        startedAt = Date()
        state = .listening
        guard beginTask() else { return }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            Self.log.error("audio engine: \(error.localizedDescription, privacy: .public)")
            stop()
            state = .failed(String(localized: "The microphone could not be started. Close other apps that use it and try again."))
            return
        }
        Self.log.info("listening, on-device \(self.onDevice)")
    }

    func stop() {
        generation += 1
        if engine.isRunning {
            engine.stop()
        }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if state == .listening { state = .idle }
    }

    /// Starts a recognition task on the running microphone. Returns false when
    /// the input has no usable format.
    @discardableResult
    private func beginTask() -> Bool {
        guard let recognizer else { return false }
        generation += 1
        let current = generation
        task?.cancel()
        request?.endAudio()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        request.taskHint = .dictation
        request.addsPunctuation = true
        self.request = request

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            Self.log.error("input format has no channels")
            stop()
            state = .failed(String(localized: "The microphone could not be started. Close other apps that use it and try again."))
            return false
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(appendingTo: request))

        let sink: @Sendable (Event) -> Void = { [weak self] event in
            Task { @MainActor in self?.handle(event, generation: current) }
        }
        task = recognizer.recognitionTask(with: request, resultHandler: Self.handler(sink))
        return true
    }

    private func handle(_ event: Event, generation current: Int) {
        guard current == generation, state == .listening else { return }
        if let text = event.text, !text.isEmpty {
            transcript = committed.isEmpty ? text : committed + " " + text
        }
        if event.isFinal {
            // The person spoke and paused: send what was heard.
            if transcript.isEmpty { restartOrGiveUp() } else { stop() }
            return
        }
        guard let error = event.error else { return }
        Self.log.error("recognition error \(error.domain, privacy: .public) \(error.code): \(error.description, privacy: .public)")
        if !transcript.isEmpty {
            stop()
            return
        }
        if Self.isNoSpeech(error) {
            restartOrGiveUp()
            return
        }
        if onDevice {
            // On-device recognition failed (often: its model is not on this
            // phone yet). Try once more with Apple's server.
            onDevice = false
            beginTask()
            return
        }
        stop()
        state = .failed(String(localized: "Speech recognition stopped. Try again, or type your message."))
    }

    /// Silence before the first word: keep listening for a while.
    private func restartOrGiveUp() {
        committed = transcript
        if Date().timeIntervalSince(startedAt) < Self.maxSilentSeconds {
            beginTask()
        } else {
            stop()
            state = .failed(String(localized: "I did not hear anything. Tap the microphone and speak."))
        }
    }

    // kAFAssistantErrorDomain codes: 1110 no speech detected, 203 retry,
    // 216 the request was replaced.
    private static func isNoSpeech(_ error: NSError) -> Bool {
        error.domain == "kAFAssistantErrorDomain" && [1110, 203, 216].contains(error.code)
    }

    struct Event: Sendable {
        let text: String?
        let isFinal: Bool
        let error: NSError?
    }

    // The audio and recognition callbacks run off the main thread, so they are
    // built outside the main actor.
    nonisolated private static func tap(appendingTo request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in request.append(buffer) }
    }

    nonisolated private static func handler(
        _ sink: @escaping @Sendable (Event) -> Void
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            sink(Event(text: result?.bestTranscription.formattedString,
                       isFinal: result?.isFinal ?? false,
                       error: error.map { $0 as NSError }))
        }
    }

    nonisolated private static func speechAuthorized() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    private static func authorize() async -> Bool {
        guard await speechAuthorized() else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }
}
