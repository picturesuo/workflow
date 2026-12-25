import AVFoundation
import CoreAudio
import os
import UniformTypeIdentifiers
import XCTest
@testable import OpenSuperWhisper

/// Word and OpenDocument types are declared by macOS, so the importer looks
/// them up instead of importing them; it reads the same files as before.
final class DocumentTypeLookupTests: XCTestCase {
    func testWordAndOpenDocumentTypesAreTheSystemDeclarations() throws {
        for (fileExtension, identifier) in [
            ("docx", "org.openxmlformats.wordprocessingml.document"),
            ("doc", "com.microsoft.word.doc"),
            ("odt", "org.oasis-open.opendocument.text")
        ] {
            let type = try XCTUnwrap(UTType(filenameExtension: fileExtension))
            XCTAssertEqual(type.identifier, identifier)
            XCTAssertTrue(type.isDeclared && !type.isDynamic, "\(identifier) is declared by the system")
            XCTAssertTrue(DocumentTextExtractor.supportedTypes.contains(type), "\(fileExtension) stays supported")
            XCTAssertTrue(DocumentTextExtractor.isSupported(URL(fileURLWithPath: "/tmp/finished.\(fileExtension)")))
        }
        XCTAssertEqual(DocumentTextExtractor.supportedTypes.count, 7, "No document type is added or lost")
    }
}

/// Reads CoreAudio's device list only: nothing records, and no privacy prompt
/// or window appears.
final class CoreAudioDeviceLookupTests: XCTestCase {
    private func uid(of deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private func device(_ id: String) -> MicrophoneService.AudioDevice {
        MicrophoneService.AudioDevice(id: id, name: "Fixture", manufacturer: nil, isBuiltIn: false)
    }

    func testDeviceUIDsTranslateToTheirCoreAudioDevices() throws {
        let service = MicrophoneService.shared
        // An unknown UID matches no device; CoreAudio answers kAudioObjectUnknown.
        let unknown = service.getCoreAudioDeviceID(for: device("WorkFlow.unknown.\(UUID().uuidString)"))
        XCTAssertEqual(unknown ?? AudioDeviceID(kAudioObjectUnknown), AudioDeviceID(kAudioObjectUnknown))

        service.refreshAvailableMicrophones()
        var translated = 0
        for microphone in service.availableMicrophones {
            guard let deviceID = service.getCoreAudioDeviceID(for: microphone) else { continue }
            XCTAssertEqual(uid(of: deviceID), microphone.id, "\(microphone.name) round-trips")
            translated += 1
        }
        print("COREAUDIO_LOOKUP enumerated=\(service.availableMicrophones.count) translated=\(translated)")

        guard let defaultInput = service.getCurrentSystemDefaultInputDevice() else {
            throw XCTSkip("This Mac has no default input device")
        }
        let defaultUID = try XCTUnwrap(uid(of: defaultInput))
        XCTAssertEqual(service.getCoreAudioDeviceID(for: device(defaultUID)), defaultInput)
    }
}

/// The bundled 11 s, 16 kHz reference recording takes the parallel
/// conversion path with no resampling, so its samples are exact.
final class SpeechAudioFingerprintTests: XCTestCase {
    private static let reference = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("jfk.wav")

    func testRealRecordingConvertsCompletely() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.reference.path))
        let converted = try await SpeechAudioReader.samples(of: Self.reference)
        let samples = try XCTUnwrap(converted)
        XCTAssertEqual(samples.count, 176_000)
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for sample in samples {
            hash = (hash ^ UInt64(sample.bitPattern)) &* 0x0000_0100_0000_01b3
        }
        print("SPEECH_AUDIO count=\(samples.count) fnv1a=\(String(hash, radix: 16))")

        // The parallel path, now awaited instead of blocking, matches one pass exactly.
        let file = try AVAudioFile(forReading: Self.reference)
        let onePass = try SpeechAudioReader.convertSegment(
            fileURL: Self.reference,
            sourceFormat: file.processingFormat,
            plan: nil,
            ratio: 16_000 / file.processingFormat.sampleRate,
            startFrame: 0,
            frameCount: file.length,
            inputChunkSize: 1_048_576
        )
        XCTAssertEqual(samples, onePass)
    }
}
