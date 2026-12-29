import AVFoundation
import Foundation
import Speech
import Testing
@testable import AuraVoice

struct RecognitionSupportTests {
    @Test func officialFrameworkErrorsDoNotBlameLanguage() {
        #expect(RecognitionFailure("kLSRErrorDomain", 102) == .assetsMissing)
        #expect(RecognitionFailure("kLSRErrorDomain", 201) == .dictationDisabled)
        #expect(RecognitionFailure("kLSRErrorDomain", 301) == .cancelled)
        #expect(RecognitionFailure("kAFAssistantErrorDomain", 1110) == .noSpeech)
        #expect(RecognitionFailure("kAFAssistantErrorDomain", 1700) == .denied)
        #expect(RecognitionFailure("kAFAssistantErrorDomain", 1100) == .busy)
        let service = RecognitionFailure("kAFAssistantErrorDomain", 1101)
        #expect(service == .service("kAFAssistantErrorDomain", 1101))
        #expect(service.message(language: "ru-RU").contains("1101"))
        #expect(!service.message(language: "ru-RU").contains("Проверьте язык"))
        #expect(RecognitionFailure.assetsMissing.message(language: "ru-RU").contains("Подготовить локальную диктовку"))
        #expect(RecognitionFailure.noInput.message(language: "ru-RU").contains("Звук → Вход"))
        #expect(RecognitionFailure.noSpeech.message(language: "ru-RU", hadDraft: true).contains("черновик сохранён"))
        let privateError = NSError(domain: "arbitrary private string", code: 123, userInfo: [NSLocalizedDescriptionKey:"secret"])
        let safe = RecognitionFailure(privateError).message(language: "ru-RU")
        #expect(safe.contains("123") && !safe.contains("secret") && !safe.contains("private"))
        #expect(RecognitionFailure(CancellationError()) == .cancelled)
        let newMissing = NSError(domain: SFSpeechError.errorDomain, code: SFSpeechError.Code.noModel.rawValue)
        #expect(RecognitionFailure(newMissing) == .assetsMissing)
    }

    @Test func actualHardwarePCMConversionAndClosureWithoutRecording() throws {
        let input = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let target = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 1024))
        buffer.frameLength = 1024
        // All-zero sample storage for a format regression test, not audio
        // synthesis, playback or recording.
        for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) }
        }
        var deliveredFrames = 0
        let sink = try #require(SpeechAudioSink(input: input, target: target) { converted in
            #expect(converted.format == target)
            deliveredFrames += Int(converted.frameLength)
            return true
        })
        sink.append(buffer)
        sink.append(buffer)
        #expect(deliveredFrames > 0 && deliveredFrames < 900)
        #expect(sink.state.frames == deliveredFrames && !sink.state.invalid)
        sink.close()
        sink.append(buffer)
        #expect(sink.state.frames == deliveredFrames)
    }

    @Test func changedAudioFormatAndRejectedBuffersAreExplicit() throws {
        let input = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let changed = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let wrong = try #require(AVAudioPCMBuffer(pcmFormat: changed, frameCapacity: 16))
        wrong.frameLength = 16
        let good = try #require(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 16))
        good.frameLength = 16
        let sink = try #require(SpeechAudioSink(input: input, target: input) { _ in Issue.record("Mismatched format reached recognizer"); return true })
        sink.append(wrong)
        #expect(sink.state.invalid && sink.state.frames == 0)
        sink.append(good)
        #expect(sink.state.frames == 0)
        let rejected = try #require(SpeechAudioSink(input: input, target: input) { _ in false })
        rejected.append(good)
        #expect(rejected.state.invalid && rejected.state.frames == 0)
    }

    @Test func modernSegmentsReplaceOnlyProvisionalText() {
        var transcript = DictationAssembly.Transcript()
        #expect(transcript.add("Привет", final: false) == "Привет")
        #expect(transcript.add("Привет мир.", final: true) == "Привет мир.")
        #expect(transcript.add("Как", final: false) == "Привет мир. Как")
        #expect(transcript.add("Как дела?", final: false) == "Привет мир. Как дела?")
        #expect(transcript.add("Как дела?", final: true) == "Привет мир. Как дела?")
        #expect(transcript.add("", final: true) == "Привет мир. Как дела?")
    }
}
