//
//  OnboardingView.swift
//  OpenSuperWhisper
//
//  Created by user on 08.02.2025.
//

import Foundation
import SwiftUI
import FluidAudio

enum OnboardingShortcutOption: String, CaseIterable {
    case keyCombination
    case fn
    case rightOption

    var modifierKey: ModifierKey {
        switch self {
        case .keyCombination: return .none
        case .fn: return .fn
        case .rightOption: return .rightOption
        }
    }

    var requiresInputMonitoring: Bool {
        modifierKey != .none
    }

    static func initialOption(
        currentModifier: ModifierKey,
        hasCompletedOnboarding: Bool
    ) -> OnboardingShortcutOption {
        guard hasCompletedOnboarding else { return .keyCombination }
        switch currentModifier {
        case .fn: return .fn
        case .rightOption: return .rightOption
        default: return .keyCombination
        }
    }
}

class OnboardingViewModel: ObservableObject {
    @Published var selectedLanguage: String {
        didSet {
            AppPreferences.shared.whisperLanguage = selectedLanguage
        }
    }
    
    @Published var selectedShortcut: OnboardingShortcutOption {
        didSet {
            let modifierKey = selectedShortcut.modifierKey
            // A Control+Fn chord would outrank the choice made here.
            if AppPreferences.shared.modifierChordHotkey != ModifierChord.none.rawValue {
                AppPreferences.shared.modifierChordHotkey = ModifierChord.none.rawValue
            }
            AppPreferences.shared.modifierOnlyHotkey = modifierKey.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }

    @Published var unifiedModels: [OnboardingUnifiedModel] = []
    @Published var selectedModelId: UUID?
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: Double = 0.0
    @Published var downloadingModelName: String?

    private var downloadTask: Task<Void, Error>?

    init() {
        let systemLanguage = LanguageUtil.getSystemLanguage()
        AppPreferences.shared.whisperLanguage = systemLanguage
        self.selectedLanguage = systemLanguage
        
        let preferences = AppPreferences.shared
        let currentHotkey = ModifierKey(rawValue: preferences.modifierOnlyHotkey) ?? .none
        let isFirstRun = !preferences.hasCompletedOnboarding
        let initialShortcut = OnboardingShortcutOption.initialOption(
            currentModifier: currentHotkey,
            hasCompletedOnboarding: preferences.hasCompletedOnboarding
        )
        self.selectedShortcut = initialShortcut
        if isFirstRun {
            // Give new users a working, permission-light default while keeping
            // Fn visible as a first-class choice below.
            preferences.modifierOnlyHotkey = initialShortcut.modifierKey.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
        
        initializeUnifiedModels()
    }

    func initializeUnifiedModels() {
        unifiedModels = OnboardingUnifiedModels.availableModels.map { model in
            var updatedModel = model
            updatedModel.isDownloaded = isFluidAudioModelDownloaded(version: model.version)
            return updatedModel
        }
        
        if selectedModelId == nil, let firstDownloaded = unifiedModels.first(where: { $0.isDownloaded }) {
            selectedModelId = firstDownloaded.id
        }
    }
    
    func isFluidAudioModelDownloaded(version: String) -> Bool {
        let asrVersion: AsrModelVersion = version == "v2" ? .v2 : .v3
        let cacheDirectory = AsrModels.defaultCacheDirectory(for: asrVersion)
        return AsrModels.modelsExist(at: cacheDirectory, version: asrVersion)
    }
    
    var canContinue: Bool {
        guard let selectedId = selectedModelId else { return false }
        return unifiedModels.contains { $0.id == selectedId && $0.isDownloaded }
    }
    
    func selectModel(_ model: OnboardingUnifiedModel) {
        selectedModelId = model.id
        
        AppPreferences.shared.fluidAudioModelVersion = model.version
        if !LanguageUtil.supportedLanguages(fluidAudioModelVersion: model.version).contains(selectedLanguage) {
            selectedLanguage = LanguageUtil.fallbackLanguage
        }
    }

    @MainActor
    func downloadModel(_ model: OnboardingUnifiedModel) async throws {
        guard !isDownloading else { return }
        try DiskSpaceUtil.ensureEnoughFreeSpaceForModelDownload()
        
        isDownloading = true
        downloadingModelName = model.name
        downloadProgress = 0.0
        
        if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
            unifiedModels[index].downloadProgress = 0.0
        }
        
        try await downloadParakeetModel(model: model, version: model.version)
    }
    
    @MainActor
    private func downloadParakeetModel(model: OnboardingUnifiedModel, version: String) async throws {
        var wasCancelled = false
        
        let modelInUse = SpeechModelChoice.parakeet(version: version)
        SpeechModelStorage.beginUse(modelInUse)
        downloadTask = Task { [self] in
            defer { SpeechModelStorage.endUse(modelInUse) }
            do {
                let asrVersion: AsrModelVersion = version == "v2" ? .v2 : .v3
                
                guard !Task.isCancelled else {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            self.unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }
                
                let modelId = model.id
                let models = try await AsrModels.downloadAndLoad(version: asrVersion) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self = self, !Task.isCancelled else { return }
                        guard let task = self.downloadTask, !task.isCancelled else { return }
                        self.downloadProgress = progress.fractionCompleted
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == modelId }) {
                            self.unifiedModels[index].downloadProgress = progress.fractionCompleted
                        }
                    }
                }
                
                guard !Task.isCancelled else {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            self.unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }
                
                let manager = AsrManager(config: .default)
                try await manager.loadModels(models)
                
                await MainActor.run {
                    if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                        unifiedModels[index].isDownloaded = true
                        unifiedModels[index].downloadProgress = 1.0
                    }
                    selectModel(model)
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 1.0
                }
            } catch is CancellationError {
                wasCancelled = true
                await MainActor.run {
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                        unifiedModels[index].downloadProgress = 0.0
                    }
                }
            } catch {
                if Task.isCancelled {
                    wasCancelled = true
                    await MainActor.run {
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                } else {
                    await MainActor.run {
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                    throw error
                }
            }
        }
        
        do {
            try await downloadTask?.value
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            if !wasCancelled {
                throw error
            }
        }
    }
    
    func cancelDownload() {
        downloadTask?.cancel()
        if let modelName = downloadingModelName {
            if let index = unifiedModels.firstIndex(where: { $0.name == modelName }) {
                unifiedModels[index].downloadProgress = 0.0
            }
        }
        isDownloading = false
        downloadingModelName = nil
        downloadProgress = 0.0
    }
}

struct OnboardingView: View {
    @StateObject private var viewModel = OnboardingViewModel()
    @StateObject private var permissionsManager = PermissionsManager()
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showError = false
    @State private var errorMessage = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                OnboardingWelcomeHeader()
                    .padding(.bottom, 8)
                
                // Language Selection
                HStack(spacing: 8) {
                    
                    Picker("Language", selection: $viewModel.selectedLanguage) {
                        ForEach(LanguageUtil.parakeetV3Languages, id: \.self) { code in
                            Text(LanguageUtil.languageNames[code] ?? code)
                                .tag(code)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 150)
                }
                
            }
            .padding(.horizontal, WFSpace.xl)
            .padding(.top, 28)
            .padding(.bottom, WFSpace.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            
            WFHairline()
            
            // Content - Scrollable area
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Shortcut Selection
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Shortcut")
                            .font(.headline)
                            .fontWeight(.semibold)
                        
                        Text("Choose how to trigger recording")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        
                        HStack(spacing: 8) {
                            OnboardingShortcutCard(
                                title: "⌥ + ~",
                                subtitle: "No Input Monitoring",
                                isSelected: viewModel.selectedShortcut == .keyCombination
                            ) {
                                viewModel.selectedShortcut = .keyCombination
                            }

                            OnboardingShortcutCard(
                                title: "Fn / 🌐",
                                subtitle: "Hold to talk",
                                isSelected: viewModel.selectedShortcut == .fn
                            ) {
                                viewModel.selectedShortcut = .fn
                            }
                            
                            OnboardingShortcutCard(
                                title: "Right ⌥",
                                subtitle: "Tap or hold",
                                isSelected: viewModel.selectedShortcut == .rightOption
                            ) {
                                viewModel.selectedShortcut = .rightOption
                            }
                        }
                        
                        if viewModel.selectedShortcut.requiresInputMonitoring {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                if !permissionsManager.hasCompletedInitialCheck {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Checking Input Monitoring…")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                } else {
                                    Image(systemName: permissionsManager.isInputMonitoringPermissionGranted
                                          ? "checkmark.circle.fill"
                                          : "exclamationmark.triangle.fill")
                                        .foregroundStyle(permissionsManager.isInputMonitoringPermissionGranted ? ThemePalette.success(colorScheme) : ThemePalette.caution(colorScheme))

                                    Text(permissionsManager.isInputMonitoringPermissionGranted
                                         ? "Input Monitoring is enabled. Only modifier-key events are observed."
                                         : "Fn and single-modifier shortcuts need Input Monitoring. No regular keystrokes are captured.")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)

                                    Spacer()
                                }

                                if permissionsManager.hasCompletedInitialCheck,
                                   !permissionsManager.isInputMonitoringPermissionGranted {
                                    Button("Enable") {
                                        permissionsManager.requestInputMonitoringPermissionOrOpenSystemPreferences()
                                    }
                                    .controlSize(.small)
                                    .accessibilityLabel("Enable Input Monitoring")
                                }
                            }
                        }

                        Text("You can change this later in Settings")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    
                    // Model Selection
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Model")
                            .font(.headline)
                            .fontWeight(.semibold)
                        
                        Text("Download a model to get started")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        
                        VStack(spacing: 8) {
                            ForEach($viewModel.unifiedModels) { $model in
                                OnboardingUnifiedModelItemView(model: $model, viewModel: viewModel)
                            }
                        }
                    }
                }
                .padding(.horizontal, WFSpace.xl)
                .padding(.vertical, WFSpace.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            
            WFHairline()
            
            // Footer with Continue button
            HStack {
                Spacer()
                Button(action: {
                    handleContinueButtonTap()
                }) {
                    HStack(spacing: 6) {
                        Text("Continue")
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .frame(minWidth: 100)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!viewModel.canContinue || viewModel.isDownloading)
            }
            .padding(.horizontal, WFSpace.xl)
            .padding(.vertical, WFSpace.lg)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemePalette.windowBackground(colorScheme))
        .alert("Download Error", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }

    private func handleContinueButtonTap() {
        appState.hasCompletedOnboarding = true
    }
}

/// The first thing a new user sees: the WorkFlow mark beside its name.
struct OnboardingWelcomeHeader: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 14) {
            WorkFlowMark(size: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text("Welcome to")
                    .font(.title3.weight(.medium))
                    .foregroundColor(.secondary)
                Text(AppIdentity.productName)
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(ThemePalette.ink(colorScheme))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct OnboardingUnifiedModelItemView: View {
    @Binding var model: OnboardingUnifiedModel
    @ObservedObject var viewModel: OnboardingViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var showError = false
    @State private var errorMessage = ""
    
    var isSelected: Bool {
        viewModel.selectedModelId == model.id
    }
    
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(model.name)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    if let pageURL = model.huggingFacePageURL,
                       let owner = huggingFaceOwner(fromPageURL: pageURL) {
                        Link(owner, destination: pageURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("View on Hugging Face")
                    }
                }
                
                Text("\(model.description) · \(model.sizeString)")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if viewModel.isDownloading && viewModel.downloadingModelName == model.name {
                    HStack(spacing: 8) {
                        ProgressView(value: model.downloadProgress)
                            .progressViewStyle(LinearProgressViewStyle())
                            .frame(height: 6)
                        Text("\(Int(model.downloadProgress * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    .padding(.top, 4)
                }
            }
            
            Spacer()
            
            if viewModel.isDownloading && viewModel.downloadingModelName == model.name {
                Button("Cancel") {
                    viewModel.cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if model.isDownloaded {
                if isSelected {
                    Label("Ready", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(ThemePalette.success(colorScheme))
                } else {
                    Button(action: {
                        viewModel.selectModel(model)
                    }) {
                        Text("Select")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else {
                Button(action: {
                    Task {
                        do {
                            try await viewModel.downloadModel(model)
                        } catch is CancellationError {
                            // Don't show error for manual cancellation
                        } catch {
                            errorMessage = error.localizedDescription
                            showError = true
                        }
                    }
                }) {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isDownloading)
            }
        }
        .padding(14)
        .onboardingCard(isSelected: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contentShape(Rectangle())
        .onTapGesture {
            if model.isDownloaded && !isSelected {
                viewModel.selectModel(model)
            }
        }
        .alert("Download Error", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }
}

struct OnboardingShortcutCard: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
            .onboardingCard(isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A choice on the welcome screen: a card, outlined in ink when chosen.
private struct OnboardingCard: ViewModifier {
    let isSelected: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: WFRadius.card, style: .continuous)
        content
            .background(ThemePalette.cardBackground(colorScheme), in: shape)
            .overlay {
                shape.strokeBorder(
                    isSelected ? ThemePalette.ink(colorScheme) : ThemePalette.cardBorder(colorScheme),
                    lineWidth: isSelected ? 1.5 : 1
                )
            }
    }
}

private extension View {
    func onboardingCard(isSelected: Bool) -> some View {
        modifier(OnboardingCard(isSelected: isSelected))
    }
}

#Preview {
    OnboardingView()
}
