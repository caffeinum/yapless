import AppKit
import AVFoundation

final class AppController {
    private let config: Config
    private let audioCapture: AudioCapture
    /// Built on first use, which is after the recording ends. Resolving
    /// credentials and hunting for local whisper binaries costs ~40ms and
    /// nothing on the record path needs it — the microphone should be live
    /// before we care how the audio will eventually be transcribed.
    private lazy var whisperEngine = WhisperEngine(config: config.whisper)
    private let outputHandler: OutputHandler
    private var overlayWindow: OverlayWindow?
    private var captioner: LiveCaptioner?
    private var captionWindow: CaptionWindow?
    private var streaming: StreamingDictation?
    private var liveInsertion: LiveInsertionSession?
    private var previousApp: NSRunningApplication?

    private var isRecording = false
    private var shouldPressEnterAfterPaste = false
    private var discarded = false
    private var currentRecordingURL: URL?
    private var recordingTimestamp: String?

    init(config: Config, inputDeviceQuery: String? = nil) {
        self.config = config
        self.audioCapture = AudioCapture()
        self.outputHandler = OutputHandler(config: config.output)

        // --input wins outright: an explicit request is honoured even if it is
        // bluetooth. Otherwise the audio config decides.
        if let query = inputDeviceQuery {
            if let match = AudioCapture.findInputDevice(matching: query) {
                print("Selected input device by --input '\(query)': \(match.name) (id=\(match.id))")
                if match.isBluetooth {
                    print("WARNING: \(match.name) is bluetooth — opening it will switch the headset to call mode")
                }
                self.audioCapture.preferredDevice = match
            } else {
                Self.abortNoDevice("no input device matched '\(query)'")
            }
        } else {
            switch AudioCapture.resolveInputDevice(config: config.audio) {
            case .chosen(let device, let reason):
                print("Input device (\(reason)): \(device.name) [\(device.transportLabel), id=\(device.id)]")
                self.audioCapture.preferredDevice = device
            case .unavailable(let reason):
                Self.abortNoDevice(reason)
            }
        }

        audioCapture.silenceFloor = Float(config.audio.silenceFloor)
        setupCallbacks()
    }

    /// A misconfigured mic must be loud — silently recording from the wrong
    /// device produces a transcript of the wrong room.
    ///
    /// Exits immediately rather than scheduling a terminate: an async teardown
    /// still lets startRecording run first, which would open the very device
    /// the config just ruled out.
    private static func abortNoDevice(_ reason: String) -> Never {
        print("ERROR: \(reason). Available inputs:")
        for d in AudioCapture.allInputDevices() {
            print("  - \(d.name) [\(d.transportLabel)]")
        }
        exit(EXIT_FAILURE)
    }

    private func setupCallbacks() {
        audioCapture.onAudioLevel = { [weak self] level in
            self?.overlayWindow?.updateAudioLevel(level)
        }
        audioCapture.onFrequencySpectrum = { [weak self] bands in
            self?.overlayWindow?.updateSpectrum(bands)
        }
        audioCapture.onConvertedBuffer = { [weak self] buffer in
            self?.streaming?.append(buffer)
        }
        audioCapture.onStartFailure = { [weak self] reason in
            self?.failRecording(reason: reason)
        }
    }

    func startRecording() {
        guard !isRecording else { return }

        let status = MicAuthorization.status
        print("Mic auth status: \(Self.describe(status))")

        switch status {
        case .authorized:
            beginRecording()
        case .notDetermined:
            print("Requesting microphone access…")
            audioCapture.requestPermission { [weak self] granted in
                if granted {
                    self?.beginRecording()
                } else {
                    self?.failPermission()
                }
            }
        case .denied, .restricted:
            failPermission()
        @unknown default:
            failPermission()
        }
    }

    private static func describe(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    private func failPermission() {
        let path = Bundle.main.executablePath ?? "yapless"
        print("ERROR: microphone access denied.")
        print("Open System Settings → Privacy & Security → Microphone and enable:")
        print("  \(path)")
        print("Then re-run yapless. (May require dragging the binary in if it does not appear.)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApplication.shared.terminate(nil)
        }
    }

    /// Headless mode: record for a fixed duration, no overlay, no keyboard capture. For testing or CLI use.
    func startHeadlessRecording(duration: Double) {
        let status = MicAuthorization.status
        guard status == .authorized || status == .notDetermined else {
            failPermission()
            return
        }

        func proceed() {
            isRecording = true
            let timestamp = ISO8601DateFormatter().string(from: Date())
            recordingTimestamp = timestamp.replacingOccurrences(of: ":", with: "-")

            audioCapture.startRecording { [weak self] audioURL in
                self?.processRecording(at: audioURL)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                guard let self = self, self.isRecording else { return }
                print("Headless: duration elapsed, stopping")
                self.isRecording = false
                self.audioCapture.stopRecording()
            }
        }

        if status == .notDetermined {
            audioCapture.requestPermission { granted in
                if granted { proceed() } else { self.failPermission() }
            }
        } else {
            proceed()
        }
    }

    private func beginRecording() {
        isRecording = true

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let safeTimestamp = timestamp.replacingOccurrences(of: ":", with: "-")
        recordingTimestamp = safeTimestamp

        // Mic first, everything else after: CoreAudio setup and AppKit's first
        // touch (~60-145ms for NSApplication alone) don't need each other, so
        // the capture is already in flight while the app and overlay come up.
        // The stream exists before the first buffer so none are missed; the
        // model load runs on its own task, queued audio waits for it.
        startStreamingIfEnabled()
        audioCapture.startRecordingInBackground { [weak self] audioURL in
            self?.processRecording(at: audioURL)
        }

        // The cue means "talk now", so it waits for the mic to really be live.
        // On a slow start it comes late instead of lying.
        let startSound = config.output.startSound
        audioCapture.onFirstBuffer = { Self.play(startSound, label: "startSound") }

        NSApplication.shared.setActivationPolicy(.accessory)
        previousApp = NSWorkspace.shared.frontmostApplication
        if config.animation.style != .dot {
            NSCursor.pointingHand.push()
        }
        // Before the overlay exists: the field to type into is whatever the
        // user was in when they started.
        attachLiveInsertion()
        showOverlay()
        if streaming == nil { startCaptionsIfEnabled() }
    }

    /// Streaming ASR + typing confirmed words into the focused field. Without
    /// an AX-trusted focused field the stream still runs (captions + a better
    /// final), and the result is pasted at the end as usual.
    private func startStreamingIfEnabled() {
        guard config.output.liveInsert else { return }
        do {
            let dictation = try StreamingDictation(modelName: config.output.liveModel)
            dictation.start()
            streaming = dictation
        } catch {
            print("liveInsert off: \(error.localizedDescription)")
        }
    }

    /// Callbacks arrive on main, so wiring them after start() loses nothing.
    private func attachLiveInsertion() {
        guard let dictation = streaming else { return }
        if let target = FocusedTarget.capture() {
            liveInsertion = LiveInsertionSession(target: target)
            print("live: target \(target.bundleID ?? "pid \(target.pid)"), inserter \(liveInsertion?.label ?? "none")")
        } else {
            print("live: no focused element (accessibility not granted, or nothing focused) — will paste at the end")
        }

        dictation.onCommit = { [weak self] words in self?.liveInsertion?.commit(words) }
        // The words are already appearing in the field; a caption bar would
        // show them twice. Only without a target is there nothing to watch.
        guard liveInsertion == nil else { return }
        let window = CaptionWindow()
        dictation.onUpdate = { committed, tentative in
            window.show(stable: committed.joined(separator: " "), tentative: tentative)
        }
        captionWindow = window
    }

    /// Live captions: preview-only, from the same audio the real transcription
    /// will use. Requires the whisper.cpp CLI — the only local backend fast
    /// enough to re-run every 1.5s.
    private func startCaptionsIfEnabled() {
        guard config.whisper.liveCaptions else { return }
        guard let binary = WhisperEngine.whisperCppCLI() else {
            print("liveCaptions enabled but no whisper-cli found — captions off")
            return
        }
        let model = WhisperEngine.whisperCppModelPath(model: config.whisper.captionModel)
        guard FileManager.default.fileExists(atPath: model) else {
            print("liveCaptions enabled but no model at \(model) — captions off")
            return
        }

        let vocabulary = config.whisper.vocabulary.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let promptParts = [config.whisper.prompt, vocabulary.isEmpty ? nil : vocabulary.joined(separator: ", ")]
        let prompt = promptParts.compactMap { $0 }.joined(separator: ". ")

        let window = CaptionWindow()
        let captioner = LiveCaptioner(
            binaryPath: binary,
            modelPath: model,
            language: config.whisper.language,
            prompt: prompt.isEmpty ? nil : prompt
        )
        captioner.onCaption = { stable, tentative in window.show(stable: stable, tentative: tentative) }
        captioner.start { [weak self] in self?.audioCapture.tailWAVData(seconds: 12) }

        self.captionWindow = window
        self.captioner = captioner
    }

    func stopRecording(pressEnter: Bool = false) {
        guard isRecording else { return }
        print("AppController.stopRecording called (pressEnter=\(pressEnter))")
        isRecording = false
        shouldPressEnterAfterPaste = pressEnter

        captioner?.stop()
        captioner = nil
        captionWindow?.close()
        captionWindow = nil

        audioCapture.stopRecording()
        overlayWindow?.showProcessingState()
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func showOverlay() {
        overlayWindow = OverlayWindow(config: config.animation)
        overlayWindow?.onStopRequested = { [weak self] pressEnter in
            self?.stopRecording(pressEnter: pressEnter)
        }
        overlayWindow?.onCancelRequested = { [weak self] in
            guard let self else { return }
            self.isRecording ? self.discardRecording() : self.cancelTranscription()
        }
        overlayWindow?.showRecordingState(activate: streaming == nil)

        if let sink = config.output.command, !sink.isEmpty {
            overlayWindow?.setSinkLabel(sink)
        }

        let info = audioCapture.preferredDevice ?? AudioCapture.defaultInputDeviceInfo()
        if let info = info {
            overlayWindow?.setMicLabel("mic: \(info.name)")
        } else {
            overlayWindow?.setMicLabel("mic: <unknown>")
        }
    }

    /// Esc / the close button while recording: stop cleanly (the wav header
    /// gets finalized, so the audio stays recoverable with --transcribe) and
    /// deliver nothing. Words live insert already typed stay — nothing is
    /// ever deleted — but typing stops at once.
    private func discardRecording() {
        guard isRecording else { return }
        print("Recording discarded — nothing will be typed, pasted or sent")
        discarded = true
        isRecording = false
        liveInsertion = nil
        streaming?.cancel()
        streaming = nil
        captioner?.stop()
        captioner = nil
        captionWindow?.close()
        captionWindow = nil
        audioCapture.stopRecording()
    }

    private func cancelTranscription() {
        print("Transcription cancelled (draft preserved)")
        if config.animation.style != .dot {
            NSCursor.pop()
        }
        hideOverlay()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApplication.shared.terminate(nil)
        }
    }

    /// Marks the moment the wait begins. Fires only once the recording has
    /// been accepted, so a refusal doesn't get both this and the error sound.
    private func playProcessingSound() {
        Self.play(config.output.processingSound, label: "processingSound")
    }

    private func playErrorSound() {
        Self.play(config.output.errorSound, label: "errorSound")
    }

    private func playRefusedSound() {
        Self.play(config.output.refusedSound, label: "refusedSound")
    }

    /// A system sound name, or an absolute path to a file. Empty/nil is
    /// silence; an unresolvable name warns, because a sound that never plays
    /// looks exactly like a feature that isn't working.
    private static func play(_ name: String?, label: String) {
        guard let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return }

        let sound = name.hasPrefix("/")
            ? NSSound(contentsOfFile: name, byReference: true)
            : NSSound(named: name)

        if sound == nil {
            print("WARNING: \(label) '\(name)' not found — no sound played")
        }
        sound?.play()
    }

    /// The mic never came up. Same treatment as a refusal — audible, visible,
    /// and it exits rather than sitting on an overlay that means nothing.
    private func failRecording(reason: String) {
        guard isRecording else { return }
        isRecording = false

        captioner?.stop()
        captioner = nil
        captionWindow?.close()
        captionWindow = nil
        streaming?.cancel()
        streaming = nil

        playErrorSound()
        overlayWindow?.setMicLabel("recording failed — \(reason)")
        overlayWindow?.showErrorState()

        if config.animation.style != .dot {
            NSCursor.pop()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.hideOverlay()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    /// Why this recording shouldn't be transcribed, or nil to proceed.
    ///
    /// Whisper invents confident sentences from silence ("Thank you for
    /// watching!") — well-formed text no downstream filter can catch. The only
    /// evidence that it isn't speech is the audio underneath it, which is why
    /// this lives here. Record path only: `--transcribe` never reaches it, so
    /// naming a recording explicitly always overrides the heuristic.
    private func silenceRefusal() -> String? {
        let required = config.audio.minVoicedSeconds
        guard required > 0 else { return nil }

        let voiced = audioCapture.voicedSeconds
        guard voiced < required else { return nil }

        return String(
            format: "only %.2fs of voice-level audio (need %.2fs above rms %.4f)",
            voiced, required, audioCapture.effectiveSilenceFloor
        )
    }

    /// Refusals must be impossible to miss: an invisible one is indistinguishable
    /// from a bug and survives for weeks. The audio is kept either way, so a
    /// wrong threshold costs a `--transcribe`, not the user's words.
    private func refuseSilentRecording(reason: String, audioURL: URL) {
        print("Refused: \(reason)")
        print("Audio kept — recover with: yapless --transcribe \(audioURL.path)")

        playRefusedSound()
        overlayWindow?.setMicLabel("no speech detected — not sent")
        overlayWindow?.showErrorState()

        if config.animation.style != .dot {
            NSCursor.pop()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.hideOverlay()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func hideOverlay() {
        overlayWindow?.animateCompletion { [weak self] in
            self?.overlayWindow?.close()
            self?.overlayWindow = nil
        }
    }

    private func processRecording(at audioURL: URL) {
        currentRecordingURL = audioURL
        if discarded {
            print("Discarded recording kept at \(audioURL.path)")
            return cancelTranscription()
        }

        // Logged on every run, not just refusals: tuning the threshold later
        // needs the distribution of accepted recordings too.
        print(String(format: "Voiced audio: %.2fs (threshold %.2fs above rms %.4f, configured %.3f)",
                     audioCapture.voicedSeconds,
                     config.audio.minVoicedSeconds,
                     audioCapture.effectiveSilenceFloor,
                     config.audio.silenceFloor))

        if let dictation = streaming, !dictation.isLoaded {
            streaming = nil
            dictation.cancel()
            print("live: model still loading at stop (CoreML recompiling) — batch transcription instead")
            Self.spawnLiveWarmup()
        }

        // The silence guard exists because whisper invents sentences from
        // silence. The streaming model outputs nothing on silence, so when it
        // runs, its own result is the verdict: words → speech, none → the
        // guard decides before batch. On the raw 3-channel built-in mic speech
        // sits only 4-13x above the room (2026-12-01), and every level-based
        // floor tried refused real dictations — which in live mode left the
        // field without the tail.
        if streaming == nil, let reason = silenceRefusal() {
            refuseSilentRecording(reason: reason, audioURL: audioURL)
            return
        }

        overlayWindow?.showProcessingState()
        playProcessingSound()

        // Streaming already decoded everything but the last ~second; its final
        // is the transcript. The batch engine only runs if streaming failed.
        if let dictation = streaming {
            streaming = nil
            dictation.finish { [weak self] result in
                switch result {
                case .success(let text) where !text.isEmpty:
                    print("Transcribed via live stream")
                    self?.saveHistoryIfEnabled(text: text, audioURL: audioURL)
                    self?.handleTranscriptionResult(text)
                case .success:
                    print("live: stream produced no text — silence guard, then batch")
                    self?.guardedBatch(audioURL: audioURL)
                case .failure(let error):
                    print("live: stream failed (\(error.localizedDescription)) — silence guard, then batch")
                    self?.guardedBatch(audioURL: audioURL)
                }
            }
            return
        }
        transcribeBatch(audioURL: audioURL)
    }

    /// Outlives this process: compiling takes longer than any recording. Own
    /// session, like --detach, so nothing that reaps this run takes it along.
    private static func spawnLiveWarmup() {
        guard let executable = Bundle.main.executablePath else { return }
        let log = StorageConfig.dataDirectory.appendingPathComponent("detached.log").path

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_set_qos_class_np(&attr, QOS_CLASS_UTILITY)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), strdup("--warm-live"), nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attr, argv, environ)
        if status == 0 {
            print("live: warming the model in the background (pid \(pid))")
        } else {
            print("live: could not start warm-up: posix_spawn \(status)")
        }
    }

    private func guardedBatch(audioURL: URL) {
        if let reason = silenceRefusal() {
            refuseSilentRecording(reason: reason, audioURL: audioURL)
            return
        }
        transcribeBatch(audioURL: audioURL)
    }

    private func transcribeBatch(audioURL: URL) {
        whisperEngine.transcribe(audioURL: audioURL) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let text):
                    self?.saveHistoryIfEnabled(text: text, audioURL: audioURL)
                    self?.handleTranscriptionResult(text)
                case .failure(let error):
                    self?.handleTranscriptionError(error)
                }
            }
        }
    }

    private func saveHistoryIfEnabled(text: String, audioURL: URL) {
        guard config.storage.saveHistory else { return }
        guard let timestamp = recordingTimestamp else { return }

        let fm = FileManager.default

        do {
            try fm.createDirectory(at: StorageConfig.transcriptionsDirectory, withIntermediateDirectories: true)

            let transcriptionDest = StorageConfig.transcriptionsDirectory.appendingPathComponent("\(timestamp).txt")
            try text.write(to: transcriptionDest, atomically: true, encoding: .utf8)

            print("Saved transcription to \(transcriptionDest.path)")
        } catch {
            print("Failed to save transcription: \(error.localizedDescription)")
        }
    }

    private func handleTranscriptionResult(_ text: String) {
        overlayWindow?.showCompletionState()

        // Restore cursor
        if config.animation.style != .dot {
            NSCursor.pop()
        }

        // Restore focus to original app before pasting
        if let app = previousApp {
            app.activate(options: [])
        }

        guard let live = liveInsertion else { return deliver(text, alreadyInserted: false) }
        liveInsertion = nil
        var settled = false
        live.finish(final: text) { [weak self] handled in
            DispatchQueue.main.async {
                guard !settled else { return print("live: field fix-up finished after the timeout — ignored") }
                settled = true
                print(handled ? "live: field reconciled with the final transcript" : "live: nothing typed live — pasting")
                self?.deliver(text, alreadyInserted: handled)
            }
        }
        // The fix-up talks to the target app over AX; an app that stops
        // answering held runs in "processing" for 5+ min (2026-11-24). If
        // nothing was ever written the field is untouched: paste as usual
        // (clipboard-only here left nothing typed at all, 2026-11-27).
        // Otherwise the field is in an unknown state — clipboard only, no
        // enter, never paste on top of it.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liveFinishTimeout) { [weak self] in
            guard !settled else { return }
            settled = true
            if !live.hasStartedTyping {
                print("live: field fix-up timed out after \(Self.liveFinishTimeout)s, nothing was typed — pasting")
                return self?.deliver(text, alreadyInserted: false) ?? ()
            }
            print("live: field fix-up timed out after \(Self.liveFinishTimeout)s — transcript on the clipboard only, no enter")
            self?.deliver(text, alreadyInserted: true, pressEnter: false)
        }
    }

    static let liveFinishTimeout: TimeInterval = 3

    private func deliver(_ text: String, alreadyInserted: Bool, pressEnter: Bool? = nil) {
        // Small delay to let the app activate
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            self.outputHandler.handle(text: text, pressEnter: pressEnter ?? self.shouldPressEnterAfterPaste,
                                      alreadyInserted: alreadyInserted) {
                self.hideOverlay()

                // Exit after completion
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    private func handleTranscriptionError(_ error: Error) {
        print("Transcription error: \(error.localizedDescription)")
        // Previously silent: a failed transcription looked identical to a
        // successful one that produced nothing.
        playErrorSound()
        overlayWindow?.showErrorState()
        if config.animation.style != .dot {
            NSCursor.pop()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.hideOverlay()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}
