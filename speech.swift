// Apple's on-device dictation model behind a C interface. It is Swift-only, which is why this file exists.
// begin → feed… → finish, then poll the result. The next take may begin and be fed while a finished one is still
// being worked out; it replaces that one when it is finished in turn.
import AVFoundation
import Speech

private let locale = Locale(identifier: "en-US")
private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

private final class Take: @unchecked Sendable {
    let lock = NSLock()
    var text = "", failed = false
    let finished = DispatchSemaphore(value: 0)
    let input: AsyncStream<AnalyzerInput>.Continuation
    private var work: Task<Void, Never>?

    init(vocab: [String]) {
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        self.input = input
        work = Task(priority: .userInitiated) { [self] in
            do {
                let model = DictationTranscriber(locale: locale, preset: .shortDictation)
                let analyzer = SpeechAnalyzer(modules: [model], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
                if !vocab.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings[.general] = vocab
                    try await analyzer.setContext(context)
                }
                let reader = Task {
                    for try await r in model.results {
                        lock.withLock { text += String(r.text.characters) }
                    }
                }
                _ = try await analyzer.analyzeSequence(stream)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await reader.value
            } catch {
                lock.withLock { failed = true }
            }
            finished.signal()
        }
    }

    func drop() { input.finish(); work?.cancel() }
}

// Main thread only.
private nonisolated(unsafe) var live: Take?
private nonisolated(unsafe) var done: Take?

private func buffer(_ n: Int, _ fill: (UnsafeMutablePointer<Int16>) -> Void) -> AnalyzerInput {
    let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
    b.frameLength = AVAudioFrameCount(n)
    fill(b.int16ChannelData![0])
    return AnalyzerInput(buffer: b)
}

/// 1 when Apple's model is on this Mac, 0 when it still has to be downloaded.
@_cdecl("clot_apple_ready") public func appleReady() -> Int32 {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var ok = false
    Task.detached {
        ok = await DictationTranscriber.installedLocales.contains { $0.identifier(.bcp47) == "en-US" }
        done.signal()
    }
    done.wait()
    return ok ? 1 : 0
}

/// Asks macOS to download the model, in the background.
@_cdecl("clot_apple_install") public func appleInstall() {
    Task.detached {
        let model = DictationTranscriber(locale: locale, preset: .shortDictation)
        try? await AssetInventory.assetInstallationRequest(supporting: [model])?.downloadAndInstall()
    }
}

@_cdecl("clot_apple_begin") public func appleBegin(_ vocab: UnsafePointer<UInt8>?, _ n: Int) {
    live?.drop()
    let words = String(decoding: UnsafeBufferPointer(start: vocab, count: n), as: UTF8.self).split(separator: "\n").map(String.init)
    live = Take(vocab: words)
    // A third of a second of near-silence first: without it the model can miss the opening word.
    live?.input.yield(buffer(5_333) { p in for i in 0..<5_333 { p[i] = Int16.random(in: -8...8) } })
}

@_cdecl("clot_apple_feed") public func appleFeed(_ pcm: UnsafePointer<Float>, _ n: Int) {
    guard n > 0 else { return }
    live?.input.yield(buffer(n) { p in for i in 0..<n { p[i] = Int16(max(-1, min(1, pcm[i])) * 32_767) } })
}

@_cdecl("clot_apple_finish") public func appleFinish() {
    done?.drop()
    done = live
    live = nil
    done?.input.finish()
}

/// Is the take last finished worked out?
@_cdecl("clot_apple_done") public func appleDone() -> Bool {
    guard let t = done else { return true }
    guard t.finished.wait(timeout: .now()) == .success else { return false }
    t.finished.signal()
    return true
}

/// Waits up to `ms` for the take last finished. The text's length, -1 when it is not ready yet, -2 when the model failed.
@_cdecl("clot_apple_result") public func appleResult(_ ms: Double, _ out: UnsafeMutablePointer<UInt8>, _ cap: Int) -> Int {
    guard let t = done else { return -2 }
    guard t.finished.wait(timeout: .now() + ms / 1000) == .success else { return -1 }
    t.finished.signal()  // stays readable
    return t.lock.withLock {
        let bytes = Array(t.text.utf8)
        if t.failed || bytes.count > cap { return -2 }
        out.update(from: bytes, count: bytes.count)
        return bytes.count
    }
}
