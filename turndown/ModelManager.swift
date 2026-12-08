import Foundation
import Observation

enum SeparatorModel: Int32, CaseIterable, Identifiable, Sendable {
    case deepFilter3 = 0
    case mossFormer2 = 1

    var id: Int32 { rawValue }

    var title: String {
        switch self {
        case .deepFilter3: return "DeepFilterNet3"
        case .mossFormer2: return "MossFormer2-SE-48K"
        }
    }

    var summary: String {
        switch self {
        case .deepFilter3:
            return String(localized: "内置轻量模型，低延迟、低内存。")
        case .mossFormer2:
            return String(localized: "48kHz 语音增强模型，处理结果更自然。")
        }
    }

    var isEmbedded: Bool {
        self == .deepFilter3
    }

    var fileName: String? {
        switch self {
        case .deepFilter3: return nil
        case .mossFormer2: return "mossformer2_se_48k.onnx"
        }
    }

    var downloadURL: URL? {
        switch self {
        case .deepFilter3:
            return nil
        case .mossFormer2:
            return URL(string: "https://huggingface.co/Oulasong/MossFormer2_SE_48K-ONNX/resolve/main/mossformer2_se_48k.onnx")
        }
    }
}

@Observable
final class ModelManager: NSObject, URLSessionDownloadDelegate {
    var downloadProgress: [SeparatorModel: Double] = [:]
    var downloadError: String?
    private var activeTasks: [SeparatorModel: URLSessionDownloadTask] = [:]
    private var modelByTaskID: [Int: SeparatorModel] = [:]
    private var urlSession: URLSession!

    // Bumped whenever a model finishes downloading or is deleted so SwiftUI refreshes
    var stateVersion: Int = 0

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 600
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    var modelsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("TurnDown/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func localURL(for model: SeparatorModel) -> URL? {
        guard let fileName = model.fileName else { return nil }
        return modelsDirectory.appendingPathComponent(fileName)
    }

    func isInstalled(_ model: SeparatorModel) -> Bool {
        _ = stateVersion
        if model.isEmbedded { return true }
        guard let url = localURL(for: model),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 1_000_000
    }

    func isDownloading(_ model: SeparatorModel) -> Bool {
        activeTasks[model] != nil
    }

    func startDownload(_ model: SeparatorModel) {
        guard !model.isEmbedded,
              let url = model.downloadURL,
              activeTasks[model] == nil else { return }

        downloadError = nil
        downloadProgress[model] = 0.001
        let task = urlSession.downloadTask(with: url)
        activeTasks[model] = task
        modelByTaskID[task.taskIdentifier] = model
        task.resume()
    }

    func cancelDownload(_ model: SeparatorModel) {
        if let task = activeTasks.removeValue(forKey: model) {
            modelByTaskID.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        downloadProgress.removeValue(forKey: model)
    }

    func deleteModel(_ model: SeparatorModel) {
        guard let url = localURL(for: model) else { return }
        try? FileManager.default.removeItem(at: url)
        stateVersion += 1
    }

    // MARK: - URLSessionDownloadDelegate

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = downloadTask.taskIdentifier
        let progress = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0.0
        Task { @MainActor in
            if let model = self.modelByTaskID[taskID] {
                self.downloadProgress[model] = max(0.01, min(0.99, progress))
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        // Move out of temporary URL immediately before delegate returns
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".onnx")
        do {
            try FileManager.default.moveItem(at: location, to: tempCopy)
        } catch {
            Task { @MainActor in
                self.downloadError = String(localized: "保存模型临时文件失败：\(error.localizedDescription)")
            }
            return
        }

        Task { @MainActor in
            guard let model = self.modelByTaskID.removeValue(forKey: taskID) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            self.activeTasks.removeValue(forKey: model)
            self.downloadProgress.removeValue(forKey: model)

            if let dest = self.localURL(for: model) {
                try? FileManager.default.removeItem(at: dest)
                do {
                    try FileManager.default.moveItem(at: tempCopy, to: dest)
                    self.stateVersion += 1
                } catch {
                    try? FileManager.default.removeItem(at: tempCopy)
                    self.downloadError = String(localized: "写入模型文件失败：\(error.localizedDescription)")
                }
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        let taskID = task.taskIdentifier
        Task { @MainActor in
            if let model = self.modelByTaskID.removeValue(forKey: taskID) {
                self.activeTasks.removeValue(forKey: model)
                self.downloadProgress.removeValue(forKey: model)
                self.downloadError = String(localized: "下载 \(model.title) 失败：\(error.localizedDescription)")
            }
        }
    }
}
