import AppKit

/// 录制、截图和导出共享的保存目录。
@MainActor
enum OutputDirectoryPicker {
    static func ensureDirectory() -> URL? {
        let settings = AppSettings.shared
        return ensureDirectory(settings: settings) { pick(startingAt: settings.outputDirectory) }
    }

    static func ensureDirectory(settings: AppSettings, choose: () -> URL?) -> URL? {
        if let directory = settings.outputDirectory, isWritableDirectory(directory) { return directory }
        guard let directory = choose(), isWritableDirectory(directory) else { return nil }
        settings.outputDirectory = directory
        return directory
    }

    static func changeDirectory() {
        let settings = AppSettings.shared
        if let directory = pick(startingAt: settings.outputDirectory) {
            settings.outputDirectory = directory
        }
    }

    private static func isWritableDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return url.isFileURL
            && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
            && FileManager.default.isWritableFile(atPath: url.path)
    }

    private static func pick(startingAt current: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("选择")
        panel.message = L("选择录屏、截图、录音和导出文件的保存位置。")
        if let current, isWritableDirectory(current) { panel.directoryURL = current }
        guard panel.runModal() == .OK, let directory = panel.url else { return nil }
        guard isWritableDirectory(directory) else {
            Toast.showError(title: L("无法写入所选文件夹"), detail: directory.path)
            return nil
        }
        return directory
    }
}
