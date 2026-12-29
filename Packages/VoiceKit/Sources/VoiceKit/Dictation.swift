import CSongyanVoice
import Foundation
import os

public enum Dictation {
    public static let sampleRate = 16_000
    public typealias Recording = AsyncThrowingStream<Data, Error>

    /// Whether dictated text keeps its closing punctuation. The values are the runtime's own.
    public enum Ending: Int, CaseIterable, Sendable {
        case off, long, on
    }

    /// Each recording has its own preview. Stop it on release so the last
    /// microphone packets and final pass need not wait for a speculative pass.
    public final class Preview: Sendable {
        private struct State {
            var stopped = false
            var receivedBytes = 0
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let present: @MainActor @Sendable (String) -> Void

        public init(show: @escaping @MainActor @Sendable (String) -> Void) {
            present = show
        }

        /// Report the cumulative PCM size before yielding each live packet.
        public func receivedAudio(through byteCount: Int) {
            // Never wait on the microphone thread. Queued PCM remains available if this hint is missed.
            _ = state.withLockIfAvailable { $0.receivedBytes = byteCount }
        }

        public func stop() {
            state.withLock { $0.stopped = true }
        }

        private var isStopped: Bool { state.withLock { $0.stopped } }

        // Keep work across release only if every packet needed to confirm
        // the same clause is already in the recording stream.
        func shouldInterrupt(requiredSamples: UInt32) -> Bool {
            if Task.isCancelled { return true }
            return state.withLock {
                $0.stopped && (requiredSamples == 0 || $0.receivedBytes < 2 * Int(requiredSamples))
            }
        }

        @MainActor func show(_ text: String) {
            // Release can occur between decoding a draft and reaching the keyboard.
            guard !Task.isCancelled, !isStopped else { return }
            present(text)
        }

        fileprivate func read(_ engine: OpaquePointer, consumedBytes: Int, into bytes: inout [CChar]) -> String? {
            // Finishing a phrase can leave speech queued. Append every packet,
            // but spend the next preview on the latest available audio.
            guard state.withLock({ !$0.stopped && consumedBytes >= $0.receivedBytes }) else { return nil }
            let count = sy_voice_preview(
                engine, &bytes, bytes.count,
                { context, requiredSamples in
                    let preview = Unmanaged<Preview>.fromOpaque(context!).takeUnretainedValue()
                    return preview.shouldInterrupt(requiredSamples: requiredSamples) ? 1 : 0
                }, Unmanaged.passUnretained(self).toOpaque())
            guard count > 0, !isStopped else { return nil }
            return bytes.withUnsafeBytes { String(bytes: $0.prefix(Int(count)), encoding: .utf8) }
        }
    }

    /// Starts opening the model on touch-down. The capture source starts producing
    /// mono PCM16 only after the hold is confirmed and stops before finishing.
    public static func recognize(
        from store: VoiceStore, polish: Bool, spaced: Bool = false, ending: Ending = .on, audio: Recording,
        preview: Preview? = nil, collectChoices: Bool
    ) async throws -> VoiceReview {
        try Task.checkCancellation()
        guard let model = store.current() else { throw VoiceError.unavailable }
        var openStatus: Int32 = 0
        guard
            let engine = sy_voice_open(
                model.folder.path, model.hasEditor && polish ? 1 : 0, spaced ? 1 : 0, Int32(ending.rawValue),
                Bundle.main.bundleURL.pathExtension == "appex" ? 1 : 0, { _ in Task.isCancelled ? 1 : 0 },
                &openStatus)
        else { throw VoiceError.engine(AsrErrorCode(status: openStatus)) }
        defer { sy_voice_close(engine) }
        if collectChoices { sy_voice_enable_review(engine) }

        var bytes = [CChar](repeating: 0, count: 64 * 1024)
        var consumedBytes = 0
        for try await chunk in audio {
            try Task.checkCancellation()
            let appendStatus = chunk.withUnsafeBytes { bytes in
                sy_voice_append(engine, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
            try Task.checkCancellation()
            guard appendStatus == 0 else { throw VoiceError.engine(AsrErrorCode(status: appendStatus)) }
            consumedBytes += chunk.count
            if let preview, let text = preview.read(engine, consumedBytes: consumedBytes, into: &bytes) {
                try Task.checkCancellation()
                await preview.show(text)
            }
        }
        try Task.checkCancellation()
        guard store.current() == model else { throw VoiceError.unavailable }
        let count = sy_voice_finish(engine, &bytes, bytes.count)
        try Task.checkCancellation()
        if count < 0 { throw VoiceError.engine(AsrErrorCode(status: count)) }
        guard let result = String(bytes: bytes.prefix(Int(count)).map { UInt8(bitPattern: $0) }, encoding: .utf8)
        else { throw VoiceError.engine(.format) }
        let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
        var choices: [VoiceReview.Choice] = []
        if collectChoices, !text.isEmpty {
            // Align against exactly what will be shown, after punctuation and number formatting.
            let length = text.utf8.count
            let size = text.withCString { sy_voice_review(engine, $0, length, &bytes, bytes.count) }
            if size > 2 {
                let json = bytes.withUnsafeBytes { Data($0.prefix(Int(size))) }
                choices = ((try? JSONDecoder().decode([VoiceReview.Choice].self, from: json)) ?? [])
                    .map { present($0, in: text, spaced: spaced) }
            }
        }
        return VoiceReview(text: text, choices: choices, spaced: spaced)
    }

    /// How dictated text reads on screen: capitals for spelled letters, and
    /// Chinese punctuation and spacing around English in Chinese text.
    static func format(_ text: String, spaced: Bool) -> String {
        var bytes = [CChar](repeating: 0, count: 2 * text.utf8.count + 64)
        let count = sy_voice_format(text, spaced ? 1 : 0, &bytes, bytes.count)
        return bytes.withUnsafeBytes { String(bytes: $0.prefix(count), encoding: .utf8) } ?? text
    }

    /// The recognizer offers words as it heard them. Show each one as it would read in this sentence.
    static func present(_ choice: VoiceReview.Choice, in text: String, spaced: Bool) -> VoiceReview.Choice {
        let source = text as NSString
        guard choice.replacement.utf8.contains(where: { $0 < 0x80 }), 0 <= choice.start, choice.start < choice.end,
            choice.end <= source.length
        else { return choice }
        let before = source.substring(to: choice.start)
        let after = source.substring(from: choice.end)
        let shown = format(before + choice.replacement + after, spaced: spaced)
        guard shown.utf16.count > before.utf16.count + after.utf16.count, shown.hasPrefix(before),
            shown.hasSuffix(after)
        else { return choice }
        let replacement = shown.dropFirst(before.count).dropLast(after.count)
            .trimmingCharacters(in: .whitespaces)
        guard !replacement.isEmpty else { return choice }
        return VoiceReview.Choice(
            start: choice.start, end: choice.end, replacement: replacement, secondary: choice.secondary,
            label: choice.label)
    }
}
