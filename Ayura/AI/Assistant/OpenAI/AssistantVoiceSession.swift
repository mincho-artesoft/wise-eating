import Foundation

/// A Realtime voice conversation with the OpenAI engine: microphone to the
/// socket, speech back, function calls run through the same toolbox, usage
/// reported to our backend, which stops the session when credits run out.
@MainActor
final class AssistantVoiceSession: ObservableObject {
    enum State: Equatable { case idle, connecting, live, ended(String?) }

    @Published private(set) var state: State = .idle
    /// The balance while the session runs, with its fraction: it goes down
    /// live, a little every few seconds, while the microphone is on.
    @Published private(set) var credits: Double?

    private let backend: AssistantBackendClient
    private let socket = AssistantRealtimeSocket()
    private let audio = AssistantRealtimeAudio()
    private weak var session: AssistantSession?
    private var sessionID: String?
    private var endTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    /// How often the app tells the server the microphone is still on.
    private static let tickSeconds: Double = 5
    /// Louder than a quiet room after noise suppression, on the filter's scale (RMS x 6): about -54 dBFS.
    private static let soundLevel: Float = 0.012

    init(backend: AssistantBackendClient = .shared) {
        self.backend = backend
    }

    /// - Parameters:
    ///   - purpose: "assistant", "constitution" (the questionnaire) or
    ///     "onboarding" (the first profile).
    ///   - speaksFirst: the assistant opens the conversation instead of
    ///     waiting for the person.
    func start(purpose: String, session: AssistantSession, speaksFirst: Bool = false) async {
        guard state != .connecting, state != .live else { return }
        self.session = session
        state = .connecting
        do {
            let secret = try await backend.clientSecret(purpose: purpose)
            sessionID = secret.sessionId
            credits = secret.wallet.exactCredits
            socket.onEvent = { [weak self] event in self?.handle(event) }
            socket.connect(model: secret.model, clientSecret: secret.clientSecret, safetyIdentifier: secret.safetyIdentifier)
            let socket = self.socket
            // A cough, a click or a knock never reaches the server: it would cut the reply off and answer it.
            let gate = RealtimeVoiceGate(judge: RealtimeNoiseCheck.verdict) { data, _ in socket.appendAudio(data) }
            let sink: @Sendable (Data) -> Void = { data in
                let level = RealtimeOwnVoiceFilter.level(data)
                Task { @MainActor in gate.admit(data, level: level, isSound: level >= Self.soundLevel) }
            }
            try audio.start(onAudio: sink)
            audio.onInterruption = { [weak self] began in
                if began { Task { await self?.stop(reason: String(localized: "Voice paused by the system.")) } }
            }
            state = .live
            startTicking()
            session.onScreenChange = { [weak self] note in self?.socket.sendAppNote(note) }
            if speaksFirst { socket.requestResponse() }
            // The backend's limit; the session is ended here as well.
            endTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Double(secret.maxMinutes * 60)))
                await self?.stop(reason: String(localized: "The voice session reached its time limit."))
            }
        } catch {
            state = .ended(error.localizedDescription)
            await stopTransport()
        }
    }

    /// Typed text during a voice conversation: shown, sent and answered by voice.
    func send(text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .live, !text.isEmpty else { return }
        session?.appendExternal(.person, text)
        socket.sendAppNote(text)
        socket.requestResponse()
    }

    /// Something the person changed on screen, for the model to know.
    func note(_ text: String) {
        guard state == .live else { return }
        socket.sendAppNote(text)
    }

    func stop(reason: String? = nil) async {
        guard state == .live || state == .connecting else { return }
        state = .ended(reason)
        await stopTransport()
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.tickSeconds))
                guard !Task.isCancelled, let self, self.state == .live, let id = self.sessionID else { return }
                guard let result = try? await self.backend.tick(sessionID: id) else { continue }
                self.credits = result.wallet.exactCredits
                if result.insufficientCredits || result.ended {
                    await self.stop(reason: String(localized: "You are out of AI credits."))
                    return
                }
            }
        }
    }

    private func stopTransport() async {
        session?.onScreenChange = nil
        tickTask?.cancel()
        tickTask = nil
        endTask?.cancel()
        endTask = nil
        audio.stop()
        socket.close()
        if let id = sessionID {
            sessionID = nil
            await backend.endSession(id)
            credits = backend.wallet?.exactCredits
        }
    }

    private func handle(_ event: AssistantRealtimeSocket.Event) {
        switch event {
        case let .audioDelta(data):
            audio.play(pcm16: data)
        case .speechStarted:
            // The person interrupts: drop what is queued; the server cancels the reply.
            audio.flushPlayback()
            session?.settleList()
        case let .assistantTranscript(text):
            session?.appendExternal(.assistant, text)
        case let .personTranscript(text, usage, itemID):
            if !text.isEmpty { session?.appendExternal(.person, text) }
            if let usage { report(eventID: itemID, kind: "transcription", usage: usage) }
            confirmIfSpokenYes(text)
        case let .responseDone(id, usage, calls):
            if let usage { report(eventID: id, kind: "response", usage: usage) }
            guard !calls.isEmpty, let toolbox = session?.toolbox else { return }
            Task { @MainActor in
                for call in calls {
                    let output = await toolbox.call(call.name, arguments: call.arguments)
                    self.socket.sendFunctionOutput(callID: call.callID, output: output)
                }
                self.session?.sync()
                self.socket.requestResponse()
            }
        case let .error(message):
            session?.appendExternal(.notice, message)
        case .closed:
            Task { await self.stop() }
        }
    }

    /// "Yes" / "да" with a card on screen confirms it, as a tap would.
    private func confirmIfSpokenYes(_ text: String) {
        guard let session, let newest = session.pending.last else { return }
        let normalized = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard AssistantSession.confirmWords.contains(normalized) else { return }
        Task { @MainActor in
            await session.confirm(newest.id)
            let note = session.messages.last?.text ?? ""
            self.socket.sendAppNote("(App: the person confirmed on screen. Result: \(note))")
        }
    }

    private func report(eventID: String, kind: String, usage: [String: Any]) {
        guard let sessionID else { return }
        Task { @MainActor in
            guard let result = try? await self.backend.reportUsage(sessionID: sessionID, eventID: eventID, kind: kind, usage: usage) else { return }
            self.credits = result.wallet.exactCredits
            if result.insufficientCredits || result.ended {
                await self.stop(reason: String(localized: "You are out of AI credits."))
            }
        }
    }
}
