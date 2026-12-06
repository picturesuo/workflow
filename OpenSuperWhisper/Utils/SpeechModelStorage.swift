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
        /// The file system's number for `location` when it was listed, so a
        /// different file put at the same path later is not removed.
        var fileNumber: Int? = nil
        var id: SpeechModelChoice { choice }
    }

    /// Where models are looked for and may be removed from.
    struct Roots {
        var parakeetFolders: [(version: String, name: String, folder: URL)]
        var whisperDirectory: URL

        static var standard: Roots {
            Roots(parakeetFolders: SpeechModelStorage.parakeetFolders, whisperDirectory: WhisperModelManager.shared.modelsDirectory)
        }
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
            guard choice != current, isParakeetFolder(parakeet.folder) else { continue }
            let bytes = allocatedSize(of: parakeet.folder)
            guard bytes > 0 else { continue }
            models.append(InstalledModel(
                choice: choice, name: parakeet.name, location: parakeet.folder, bytes: bytes,
                fileNumber: fileNumber(of: parakeet.folder)
            ))
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: whisperDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent != bundledWhisperFilename && isWhisperModelFile(file) {
            let choice = SpeechModelChoice.whisper(filename: file.lastPathComponent)
            guard choice != current else { continue }
            models.append(InstalledModel(
                choice: choice, name: whisperName(file.lastPathComponent), location: file, bytes: allocatedSize(of: file),
                fileNumber: fileNumber(of: file)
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

    struct NotAModel: LocalizedError {
        let name: String
        var errorDescription: String? { "\(name) is no longer a speech model WorkFlow can remove." }
    }

    /// Deletes one model's files after checking again that they are what
    /// `unusedModels` offered from `roots`: a Whisper model file in its
    /// folder, or a Parakeet version's own cache folder, still the same file
    /// as when it was listed. The caller checks that the model is not in use.
    static func remove(_ model: InstalledModel, in roots: Roots = .standard) throws {
        let isModel: Bool = switch model.choice {
        case .parakeet(let version):
            roots.parakeetFolders.contains { $0.version == version && samePlace($0.folder, model.location) }
                && isParakeetFolder(model.location)
        case .whisper(let filename):
            model.location.lastPathComponent == filename && filename != bundledWhisperFilename
                && samePlace(model.location.deletingLastPathComponent(), roots.whisperDirectory)
                && isWhisperModelFile(model.location)
                && allocatedSize(of: model.location) == model.bytes
        }
        guard isModel, model.fileNumber == nil || fileNumber(of: model.location) == model.fileNumber else {
            throw NotAModel(name: model.name)
        }
        try FileManager.default.removeItem(at: model.location)
    }

    /// Whether two paths name the same place, however their folders are
    /// spelled (the temporary folder is reached through a link, for one).
    /// Only the folders are resolved, so a link at the end is not followed.
    static func samePlace(_ a: URL, _ b: URL) -> Bool {
        func spelled(_ url: URL) -> String {
            let url = url.standardizedFileURL
            return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
        }
        return spelled(a) == spelled(b)
    }

    static func fileNumber(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? Int
    }

    /// A real folder, not a link, so removal never follows one elsewhere.
    static func isParakeetFolder(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    /// A regular `.bin` file that starts with whisper.cpp's model magic,
    /// the bytes "lmgg" (GGML_FILE_MAGIC read little-endian).
    static func isWhisperModelFile(_ url: URL) -> Bool {
        guard url.pathExtension == "bin",
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data("lmgg".utf8)
    }

    /// Whether WorkFlow's model list can download `choice` again.
    static func canDownloadAgain(_ choice: SpeechModelChoice) -> Bool {
        switch choice {
        case .parakeet(let version):
            SettingsFluidAudioModels.availableModels.contains { $0.version == version }
        case .whisper(let filename):
            SettingsDownloadableModels.availableModels.contains { $0.filename == filename }
        }
    }

    // MARK: Models in use

    /// Models a download, an engine load, the loaded engine or a recognition
    /// is using, counted so overlapping work keeps a model until the last of
    /// it ends, whichever window started it. Removal refuses them.
    @MainActor private static var uses: [SpeechModelChoice: Int] = [:]

    @MainActor static func beginUse(_ choice: SpeechModelChoice) {
        uses[choice, default: 0] += 1
    }

    @MainActor static func endUse(_ choice: SpeechModelChoice) {
        guard let count = uses[choice] else { return }
        uses[choice] = count > 1 ? count - 1 : nil
    }

    @MainActor static func isInUse(_ choice: SpeechModelChoice) -> Bool {
        uses[choice] != nil
    }

    /// The model a made engine loads, or nil for another kind of engine.
    static func choice(of engine: any TranscriptionEngine) -> SpeechModelChoice? {
        if let fluid = engine as? FluidAudioEngine { return .parakeet(version: fluid.modelVersion) }
        if let whisper = engine as? WhisperEngine, let path = whisper.modelPath {
            return .whisper(filename: URL(fileURLWithPath: path).lastPathComponent)
        }
        return nil
    }

    /// The model the saved engine preference names. Every Settings window
    /// and the engine read this one record, never a window's own copy.
    static func engineChoice(_ preferences: AppPreferences = .shared) -> SpeechModelChoice {
        preferences.selectedEngine == "fluidaudio"
            ? .parakeet(version: preferences.fluidAudioModelVersion)
            : .whisper(filename: URL(fileURLWithPath: preferences.selectedWhisperModelPath ?? "").lastPathComponent)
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
