import Foundation
import XCTest

@testable import VoiceKit

extension Dictation {
    fileprivate static func transcribe(
        from store: VoiceStore, polish: Bool, audio: Recording, preview: Preview? = nil
    ) async throws -> String {
        try await recognize(from: store, polish: polish, audio: audio, preview: preview, collectChoices: false).text
    }
}

final class DictationTests: XCTestCase {
    @MainActor
    func testReleaseFinishesOnlyConfirmedSpeechAndDropsQueuedDrafts() async {
        var shown: [String] = []
        let preview = Dictation.Preview { shown.append($0) }
        let boundary: UInt32 = 198_400
        preview.receivedAudio(through: 2 * (Int(boundary) - 1))
        preview.show("one")
        let queued = Task { @MainActor in preview.show("two") }
        preview.stop()
        await queued.value
        XCTAssertEqual(shown, ["one"])
        XCTAssertTrue(preview.shouldInterrupt(requiredSamples: boundary))
        preview.receivedAudio(through: 2 * Int(boundary))
        XCTAssertFalse(preview.shouldInterrupt(requiredSamples: boundary))
        XCTAssertTrue(preview.shouldInterrupt(requiredSamples: 0))

        let cancelled = Task { @MainActor in
            preview.shouldInterrupt(requiredSamples: boundary)
        }
        cancelled.cancel()
        let interrupted = await cancelled.value
        XCTAssertTrue(interrupted)
    }

    func testAsrErrorCodeMapsAllSevenNativeCodes() {
        let expected: [(Int32, AsrErrorCode)] = [
            (-1, .invalid),
            (-2, .io),
            (-3, .format),
            (-4, .limit),
            (-5, .noAudio),
            (-6, .memory),
            (-7, .cancelled),
        ]
        XCTAssertEqual(AsrErrorCode.allCases.count, 7)
        for (status, code) in expected {
            XCTAssertEqual(AsrErrorCode(status: status), code)
            XCTAssertEqual(code.rawValue, status)
        }
        XCTAssertEqual(AsrErrorCode(status: -99), .invalid)
        XCTAssertEqual(AsrErrorCode(status: 0), .invalid)
    }

    func testMixedLanguageTextUsesChinesePunctuationAndTheChosenSpacing() {
        let heard = "请打开 wifi,然后把 usb插上."
        XCTAssertEqual(Dictation.format(heard, spaced: false), "请打开wifi，然后把USB插上。")
        XCTAssertEqual(Dictation.format(heard, spaced: true), "请打开 wifi，然后把 USB 插上。")
        XCTAssertEqual(Dictation.format("plan b, okay.", spaced: false), "plan B, okay.")
        XCTAssertEqual(Dictation.format("", spaced: true), "")
    }

    func testAlternativesReadLikeTheSentenceAroundThem() {
        func shown(_ replacement: String, _ text: String, _ range: Range<Int>, spaced: Bool = false) -> String {
            let choice = VoiceReview.Choice(start: range.lowerBound, end: range.upperBound, replacement: replacement)
            return Dictation.present(choice, in: text, spaced: spaced).replacement
        }
        XCTAssertEqual(shown("api", "请调用RPI接口。", 3..<6), "API")
        XCTAssertEqual(shown("api", "请调用 RPI 接口。", 4..<7, spaced: true), "API")
        XCTAssertEqual(shown("app", "这个诶很好。", 2..<3, spaced: true), "app")
        XCTAssertEqual(shown("like 这么", "😀我like这样的设计", 3..<9), "like这么")
        XCTAssertEqual(shown("a", "I have the plan.", 7..<10), "a")
        XCTAssertEqual(shown("黎明", "查李明。", 1..<3), "黎明")
        XCTAssertEqual(shown("api", "短", 0..<9), "api")
    }

    func testAnUnreadableImportDoesNotActivateAndLeavesNothingBehind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceStore(container: root)
        // iOS can kill the app in the middle of a download.
        let abandoned = store.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        do {
            _ = try await store.install { url in
                XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
                try Data("not a model".utf8).write(to: url.appendingPathComponent("mandarin.syad"))
            }
            XCTFail("An unreadable model was installed")
        } catch VoiceError.unavailable {}
        XCTAssertNil(store.current())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.root.path), [])
    }

    @MainActor
    func testLocalSpeechAndCancellation() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SONGYAN_VOICE_FIXTURE"] else {
            throw XCTSkip("Provide the S package and paired PCM16/text test clips")
        }
        let fixture = URL(fileURLWithPath: folder)
        let store = VoiceStore(container: fixture)
        let model = try await store.install { folder in
            for item in ["mandarin.syad", "voice.syav", "voice.sypost"] {
                try FileManager.default.linkItem(
                    at: fixture.appendingPathComponent(item), to: folder.appendingPathComponent(item))
            }
        }
        defer { try? store.remove() }
        XCTAssertEqual(model, store.current())
        do {
            _ = try await store.install { _ in }
            XCTFail("An empty package was installed")
        } catch VoiceError.unavailable {}
        do {
            _ = try await store.install { folder in
                for item in ["mandarin.syad", "voice.syav"] {
                    try FileManager.default.linkItem(
                        at: fixture.appendingPathComponent(item), to: folder.appendingPathComponent(item))
                }
                try Data("not a postproc".utf8).write(to: folder.appendingPathComponent("voice.sypost"))
            }
            XCTFail("A package with a broken voice.sypost was installed")
        } catch VoiceError.unavailable {}
        XCTAssertEqual(model, store.current())
        let waiting = Dictation.Recording.makeStream()
        let take = Task { try await Dictation.transcribe(from: store, polish: false, audio: waiting.stream) }
        try await Task.sleep(for: .milliseconds(50))
        take.cancel()
        do {
            _ = try await take.value
            XCTFail("Cancelling a take must not return a transcript")
        } catch is CancellationError {}
        func words(_ value: String) -> String {
            value.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        for name in ["mandarin", "mixed", "silence"] {
            let pcm = try Data(contentsOf: fixture.appendingPathComponent(name + ".pcm"))
            let expected = try String(contentsOf: fixture.appendingPathComponent(name + ".txt"), encoding: .utf8)
            for polish in [false, true] {
                let audio = Dictation.Recording { sink in
                    // Unpaced playback can drain the entire stream during
                    // one preview cooldown. Start it with audible speech.
                    let first = polish ? min(2 * Dictation.sampleRate * 2, pcm.count) : 0
                    if first > 0 { sink.yield(pcm.prefix(first)) }
                    for offset in stride(from: first, to: pcm.count, by: 3200) {
                        sink.yield(pcm.subdata(in: offset..<min(offset + 3200, pcm.count)))
                    }
                    sink.finish()
                }
                var drafts: [String] = []
                let preview = Dictation.Preview { drafts.append($0) }
                let result = try await Dictation.transcribe(
                    from: store, polish: polish, audio: audio, preview: polish ? preview : nil)
                if polish {
                    if name == "silence" {
                        XCTAssertTrue(drafts.isEmpty)
                    } else {
                        XCTAssertTrue(drafts.contains { !words($0).isEmpty }, name)
                    }
                }
                XCTAssertEqual(words(result), words(expected))
            }
        }

        // A busy recognizer can receive a burst after a phrase boundary. The
        // first caption must cover the same speech as one contiguous packet.
        let mixed = try Data(contentsOf: fixture.appendingPathComponent("mixed.pcm"))
        let burst = mixed.prefix(2 * Dictation.sampleRate * 2)
        func queued(_ packet: Int, release: Bool = false) async throws -> (draft: String?, final: VoiceReview) {
            var first: String?
            let preview = Dictation.Preview { if first == nil { first = $0 } }
            let audio = Dictation.Recording.makeStream()
            for offset in stride(from: 0, to: burst.count, by: packet) {
                let end = min(offset + packet, burst.count)
                if release && end == burst.count { preview.stop() }
                preview.receivedAudio(through: end)
                audio.continuation.yield(burst.subdata(in: offset..<end))
            }
            audio.continuation.finish()
            let result = try await Dictation.recognize(
                from: store, polish: true, audio: audio.stream, preview: preview, collectChoices: true)
            return (first, result)
        }
        let contiguous = try await queued(burst.count)
        let packets = try await queued(1280)
        XCTAssertEqual(packets.draft, try XCTUnwrap(contiguous.draft))
        XCTAssertEqual(packets.final, contiguous.final)
        // A flush after release may still contain the last spoken words.
        let flushed = try await queued(burst.count / 2, release: true)
        XCTAssertNil(flushed.draft)
        XCTAssertEqual(flushed.final, contiguous.final)

        // The first phrase can finish while the microphone is still open.
        // A different packet size must not drop either side of the pause.
        let bytesPerSecond = Dictation.sampleRate * 2
        var recording = Data(count: 14 * bytesPerSecond)
        var expected = ""
        for (name, start) in [("mandarin", 0), ("mixed", 8)] {
            let audio = try Data(contentsOf: fixture.appendingPathComponent(name + ".pcm"))
            let offset = start * bytesPerSecond
            recording.replaceSubrange(offset..<(offset + audio.count), with: audio)
            expected += try String(contentsOf: fixture.appendingPathComponent(name + ".txt"), encoding: .utf8)
        }
        var reference: VoiceReview?
        for packet in [1280, 1934] {
            let preview = packet == 1280 ? Dictation.Preview { _ in XCTFail("A draft arrived after release") } : nil
            let audio = Dictation.Recording { sink in
                for index in stride(from: 0, to: recording.count, by: packet) {
                    let end = min(index + packet, recording.count)
                    if end == recording.count { preview?.stop() }
                    preview?.receivedAudio(through: end)
                    sink.yield(recording.subdata(in: index..<end))
                }
                sink.finish()
            }
            let result = try await Dictation.recognize(
                from: store, polish: false, audio: audio, preview: preview, collectChoices: true)
            XCTAssertEqual(words(result.text), words(expected))
            if let reference {
                XCTAssertEqual(result, reference)
            } else {
                reference = result
            }
        }
        // A new frame after a ten-second draft gives the recognizer a chance
        // to prepare a pause while more audio is still arriving.
        let checkpoint = 10 * bytesPerSecond
        let live = Dictation.Recording { sink in
            sink.yield(recording.prefix(checkpoint))
            sink.yield(recording.subdata(in: checkpoint..<(checkpoint + 640)))
            sink.yield(recording.suffix(from: checkpoint + 640))
            sink.finish()
        }
        let confirmed = try await Dictation.recognize(
            from: store, polish: false, audio: live, preview: Dictation.Preview { _ in }, collectChoices: true)
        XCTAssertEqual(confirmed, try XCTUnwrap(reference))

        // AISHELL-3 aishell3_000_011540, mono 16 kHz PCM. The two pronouns
        // sound identical. Review must offer both without changing the default.
        if let path = ProcessInfo.processInfo.environment["SONGYAN_VOICE_REVIEW_PCM"] {
            let pcm = try Data(contentsOf: URL(fileURLWithPath: path))
            func speech() -> Dictation.Recording {
                Dictation.Recording { sink in
                    sink.yield(pcm)
                    sink.finish()
                }
            }
            let direct = try await Dictation.transcribe(from: store, polish: true, audio: speech())
            let review = try await Dictation.recognize(
                from: store, polish: true, audio: speech(), preview: Dictation.Preview { _ in }, collectChoices: true)
            XCTAssertEqual(review.text, direct)
            let choice = try XCTUnwrap(review.choices.first(where: { ["他", "她"].contains($0.replacement) }))
            let range = NSRange(location: choice.start, length: choice.end - choice.start)
            let original = try XCTUnwrap(Range(range, in: review.text))
            XCTAssertEqual(Set([String(review.text[original]), choice.replacement]), Set(["他", "她"]))
        }
        let duringPause = Dictation.Recording.makeStream()
        let active = Task { try await Dictation.transcribe(from: store, polish: false, audio: duringPause.stream) }
        duringPause.continuation.yield(recording)
        try await Task.sleep(for: .milliseconds(120))
        active.cancel()
        duringPause.continuation.finish()
        do {
            _ = try await active.value
            XCTFail("A cancelled recording must discard earlier phrases")
        } catch is CancellationError {}
    }
}
