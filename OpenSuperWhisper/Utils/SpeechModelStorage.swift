import FluidAudio
import Foundation

/// Speech models on this Mac that the selected model does not use, with the
/// space each takes, and their removal.
enum SpeechModelStorage {
    struct InstalledModel: Identifiable, Equatable {
        let choice: SpeechModelChoice
        let name: String
        /// A Parakeet version's folder, or a Whisper model file.
        let location: URL
        let bytes: Int64
        var id: SpeechModelChoice { choice }
    }

    /// The Whisper model WorkFlow ships inside the app and copies back into
    /// the models folder at every launch, so removing it frees nothing.
    static let bundledWhisperFilename = "ggml-tiny.en.bin"

    /// Downloaded models other than `current`, largest first. `parakeetFolders`
    /// maps each Parakeet version to its folder; a version whose folder is
    /// missing is not installed.
    static func unusedModels(
        current: SpeechModelChoice,
        parakeetFolders: [(version: String, name: String, folder: URL)],
        whisperDirectory: URL,
        whisperName: (String) -> String
    ) -> [InstalledModel] {
        var models: [InstalledModel] = []
        for parakeet in parakeetFolders {
            let choice = SpeechModelChoice.parakeet(version: parakeet.version)
            guard choice != current, FileManager.default.fileExists(atPath: parakeet.folder.path) else { continue }
            let bytes = allocatedSize(of: parakeet.folder)
            guard bytes > 0 else { continue }
            models.append(InstalledModel(choice: choice, name: parakeet.name, location: parakeet.folder, bytes: bytes))
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: whisperDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "bin" && file.lastPathComponent != bundledWhisperFilename {
            let choice = SpeechModelChoice.whisper(filename: file.lastPathComponent)
            guard choice != current else { continue }
            models.append(InstalledModel(
                choice: choice, name: whisperName(file.lastPathComponent), location: file, bytes: allocatedSize(of: file)
            ))
        }
        return models.sorted { $0.bytes > $1.bytes }
    }

    /// The Parakeet versions WorkFlow offers, with FluidAudio's own folders.
    static var parakeetFolders: [(version: String, name: String, folder: URL)] {
        SettingsFluidAudioModels.availableModels.map { model in
            (model.version, model.name, AsrModels.defaultCacheDirectory(for: model.version == "v2" ? .v2 : .v3))
        }
    }

    /// Deletes one model's files. Never the current model: the caller passes
    /// only what `unusedModels` returned for the current choice.
    static func remove(_ model: InstalledModel) throws {
        try FileManager.default.removeItem(at: model.location)
    }

    /// Bytes on disk of a file, or of every file inside a folder.
    static func allocatedSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else {
            return Int64((try? url.resourceValues(forKeys: keys))?.totalFileAllocatedSize ?? 0)
        }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
