import CoreAudio
import Foundation
import Observation

enum TurnDownPreset: String, CaseIterable, Identifiable {
    case gentle = "轻度"
    case balanced = "平衡"
    case aggressive = "强力"

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .gentle: return String(localized: "轻度")
        case .balanced: return String(localized: "平衡")
        case .aggressive: return String(localized: "强力")
        }
    }
}

@Observable
final class TurnDownViewModel {
    let modelManager = ModelManager()
    let menuIcon = MenuBarIconAnimator()

    var availableApps: [AudioAppInfo] = []
    var selectedAppID: String?
    var searchText: String = ""

    var selectedModel: SeparatorModel = .deepFilter3
    var selectedPreset: TurnDownPreset? = .balanced
    var isLoadingModel: Bool = false
    private var isApplyingPreset: Bool = false

    var isActive: Bool = false {
        didSet { menuIcon.setActive(isActive && !isBypassed) }
    }
    var isBypassed: Bool = false {
        didSet {
            menuIcon.setActive(isActive && !isBypassed)
            syncParameters()
        }
    }

    // DSP Parameters
    var wetMix: Double = 1.0 {
        didSet {
            if !isApplyingPreset { selectedPreset = nil }
            syncParameters()
        }
    }
    var attenLimitDB: Double = 26.0 {
        didSet {
            if !isApplyingPreset { selectedPreset = nil }
            syncParameters()
        }
    }
    var vocalGainDB: Double = 2.0 {
        didSet {
            if !isApplyingPreset { selectedPreset = nil }
            syncParameters()
        }
    }
    var highPassHz: Double = 80.0 {
        didSet {
            if !isApplyingPreset { selectedPreset = nil }
            syncParameters()
        }
    }
    var postFilterBeta: Double = 0.0 {
        didSet {
            if !isApplyingPreset { selectedPreset = nil }
            syncParameters()
        }
    }
    var midOnly: Bool = true {
        didSet { syncParameters() }
    }
    var vocalLeveler: Bool = true {
        didSet { syncParameters() }
    }

    // Telemetry
    var inputLevel: Float = 0.0
    var outputLevel: Float = 0.0
    var estimatedSNR: Float = 0.0
    var inferenceMs: Float = 0.0
    var isReceivingAudio: Bool = false

    var errorMessage: String?

    private let engine = ProcessTapEngine()
    private var telemetryTimer: Timer?
    private var appRefreshTimer: Timer?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?

    var filteredApps: [AudioAppInfo] {
        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return availableApps
        }
        return availableApps.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            ($0.bundleIdentifier?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    var selectedApp: AudioAppInfo? {
        availableApps.first { $0.id == selectedAppID }
    }

    init() {
        syncParameters()
        refreshApps()
        startTimers()
        installDefaultOutputDeviceListener()
    }

    func refreshApps() {
        let fetched = AudioAppDiscovery.fetchAudioApps()
        self.availableApps = fetched

        if selectedAppID == nil {
            if let bili = fetched.first(where: {
                $0.name.localizedCaseInsensitiveContains("bili") ||
                ($0.bundleIdentifier?.localizedCaseInsensitiveContains("bili") ?? false)
            }) {
                selectedAppID = bili.id
            } else if let playing = fetched.first(where: { $0.isPlayingAudio }) {
                selectedAppID = playing.id
            } else {
                selectedAppID = fetched.first?.id
            }
        }
    }

    func selectApp(_ app: AudioAppInfo) {
        let wasActive = isActive
        let changed = selectedAppID != app.id
        selectedAppID = app.id
        if wasActive && changed {
            startProcessing()
        }
    }

    func selectModel(_ model: SeparatorModel) {
        guard modelManager.isInstalled(model) else {
            modelManager.startDownload(model)
            return
        }
        let changed = selectedModel != model
        selectedModel = model
        // Adjust sensible default attenuation when switching to dedicated music separation
        if changed {
            isApplyingPreset = true
            switch model {
            case .deepFilter3:
                attenLimitDB = 26.0
                postFilterBeta = 0.0
            case .mossFormer2:
                attenLimitDB = 40.0
            }
            selectedPreset = .balanced
            isApplyingPreset = false
        }
        if isActive && changed {
            startProcessing()
        }
    }

    func toggleProcessing() {
        if isActive {
            stopProcessing()
        } else {
            startProcessing()
        }
    }

    func startProcessing() {
        errorMessage = nil
        refreshApps()

        guard let target = selectedApp else {
            errorMessage = String(localized: "请先在列表中选择一个正在运行或播放声音的应用（如 Bilibili）。")
            isActive = false
            return
        }

        guard modelManager.isInstalled(selectedModel) else {
            errorMessage = String(localized: "模型 \(selectedModel.title) 尚未下载，请先点击下载按钮。")
            isActive = false
            return
        }

        let model = selectedModel
        let modelPath = modelManager.localURL(for: model)?.path
        let processIDs = target.processObjectIDs

        isLoadingModel = true
        let eng = self.engine
        Task.detached(priority: .userInitiated) {
            do {
                try eng.start(processObjectIDs: processIDs, model: model, modelPath: modelPath)
                await MainActor.run {
                    self.isLoadingModel = false
                    self.isActive = true
                    self.syncParameters()
                }
            } catch {
                await MainActor.run {
                    self.isLoadingModel = false
                    self.isActive = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func stopProcessing() {
        isActive = false
        isLoadingModel = false
        inputLevel = 0
        outputLevel = 0
        estimatedSNR = 0
        inferenceMs = 0
        isReceivingAudio = false
        let eng = self.engine
        Task.detached(priority: .userInitiated) {
            eng.stop()
        }
    }

    func applyPreset(_ preset: TurnDownPreset) {
        isApplyingPreset = true
        defer { isApplyingPreset = false }
        selectedPreset = preset
        switch preset {
        case .gentle:
            wetMix = 1.0
            attenLimitDB = 16.0
            vocalGainDB = 1.0
            highPassHz = 60.0
            postFilterBeta = 0.0
            vocalLeveler = true
        case .balanced:
            wetMix = 1.0
            attenLimitDB = (selectedModel == .mossFormer2) ? 40.0 : 28.0
            vocalGainDB = 2.0
            highPassHz = 80.0
            postFilterBeta = 0.0
            vocalLeveler = true
        case .aggressive:
            wetMix = 1.0
            attenLimitDB = 100.0
            vocalGainDB = 3.0
            highPassHz = 100.0
            postFilterBeta = 0.015
            vocalLeveler = true
        }
    }

    private func syncParameters() {
        let bypassed = isBypassed
        let wet = Float(wetMix)
        let atten = Float(attenLimitDB)
        let gain = Float(vocalGainDB)
        let hp = Float(highPassHz)
        let pf = Float(postFilterBeta)
        let mid = midOnly
        let lvl = vocalLeveler

        engine.parameters.update { v in
            v.isBypassed = bypassed
            v.wetMix = wet
            v.attenLimitDB = atten
            v.vocalGainDB = gain
            v.highPassHz = hp
            v.postFilterBeta = pf
            v.midOnly = mid
            v.vocalLeveler = lvl
        }
    }

    private func startTimers() {
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                let t = self.engine.parameters.readTelemetry()
                self.inputLevel = t.inputRMS
                self.outputLevel = t.outputRMS
                self.estimatedSNR = t.estimatedSNR
                self.inferenceMs = t.inferenceMs
                self.isReceivingAudio = t.isReceivingAudio
            }
        }

        appRefreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshApps()
            }
        }
    }

    private func installDefaultOutputDeviceListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.startProcessing()
            }
        }
        self.deviceListenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }
}
