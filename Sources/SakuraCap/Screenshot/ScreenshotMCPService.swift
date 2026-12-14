// [INPUT]: 经过本地 MCP 桥接传入的截图、录屏、素材 ID、标注与剪辑参数。
// [OUTPUT]: 截图标注和 PNG、录制状态和视频 ID、多源拼接及工作台媒体导出。
// [POS]: 复用原生录制控制器、视频工作台引擎、OCR worker、标注画布和输出目录。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import AVFoundation
import Darwin
import ScreenCaptureKit

struct ScreenshotMCPRequest: Decodable {
    let method: String
    var target_id: String?
    var asset_id: UUID?
    var query: String?
    var annotations: [Mark]?
    var filename: String?
    var duration_seconds: Double?
    var system_audio: Bool?
    var microphone: Bool?
    var microphone_device_id: String?
    var codec: String?
    var quality: String?
    var custom_bitrate_mbps: Double?
    var fps: Int?
    var resolution: String?
    var color_space: String?
    var show_cursor: Bool?
    var countdown: Bool?
    var click_indicators: Bool?
    var key_display: Bool?
    var camera_pip: Bool?
    var camera_device_id: String?
    var camera_size: Double?
    var camera_corner: String?
    var camera_mirror: Bool?
    var show_fps_overlay: Bool?
    var sound_cues: Bool?
    var all_displays: Bool?
    var region: RecordingRegion?
    var recording_id: UUID?
    var paused: Bool?
    var video_id: UUID?
    var edit: WorkbenchMCPEdit?
    var segments: [VideoSegment]?

    struct VideoSegment: Decodable {
        let video_id: UUID
        let start: Double?
        let end: Double?
    }
    var source_start: Double?
    var source_end: Double?
    var locale: String?

    struct Point: Decodable {
        let x: Double
        let y: Double
    }

    struct Box: Decodable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct RecordingRegion: Decodable {
        let display_id: UInt32
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct Mark: Decodable {
        let type: String
        var box: Box?
        var from: Point?
        var to: Point?
        var at: Point?
        var text: String?
        var color: String?
        var points: [Point]?
        var line_width: Double?
        var filled: Bool?
        var font_size: Double?
        var text_width: Double?
        var style: String?
        var strength: Double?
        var number: Int?
    }
}

struct ScreenshotMCPError: Error {
    let code: String
    let message: String

    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

@MainActor
final class ScreenshotMCPService {
    private struct Asset {
        let image: CGImage
        var marks: [Annotation] = []
        var crop: CGRect?
        var nextNumber = 1
    }

    private struct VideoAsset {
        let id: UUID
        let url: URL
        let duration: Double
    }

    private struct RecordingJob {
        let targetName: String
        var state = "preparing"
        var elapsedSeconds: Double = 0
        var videoIDs: [UUID] = []
        var error: String?
    }

    private var assets: [UUID: Asset] = [:]
    private var order: [UUID] = []
    private var videos: [UUID: VideoAsset] = [:]
    private var videoOrder: [UUID] = []
    private var recordingController: RecordingController?
    private var recordingJobs: [UUID: RecordingJob] = [:]
    private var activeRecordingID: UUID?
    private var preparingRecordingRequest = false
    private var busy = false
    private var generation = 0
    private static let pixelBudget = 40_000_000
    private static let maxRecordingDuration: Double = 14_400

    func attach(recordingController: RecordingController) {
        self.recordingController = recordingController
    }

    func clear() {
        generation += 1
        assets.removeAll()
        order.removeAll()
        // Do not start a pending capture after disable. An already-running visible recording
        // remains under native HUD control (and retains its original duration limit).
        if activeRecordingID != nil, let controller = recordingController,
           controller.state == .preparing || controller.state == .countdown {
            controller.stop()
        }
        activeRecordingID = nil
        recordingJobs.removeAll()
        videos.removeAll()
        videoOrder.removeAll()
    }

    func execute(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        // Recorder controls must remain usable while a screenshot or media export is busy.
        switch request.method {
        case "recording_status": return try recordingStatus(request)
        case "stop_recording": return try await stopRecording(request)
        case "pause_recording": return try setRecordingPaused(request, paused: true)
        case "resume_recording": return try setRecordingPaused(request, paused: false)
        case "start_recording": return try await startRecording(request)
        default: break
        }
        guard !busy else { throw ScreenshotMCPError("busy", "A screenshot or media command is running. Retry after it finishes.") }
        guard #available(macOS 14.0, *) else {
            throw ScreenshotMCPError("unsupported_os", "Screenshot MCP requires macOS 14 or later.")
        }
        busy = true
        defer { busy = false }
        let epoch = generation
        switch request.method {
        case "list_capture_targets":
            let content = try await shareableContent()
            return ["targets": targets(content)]
        case "take_screenshot":
            guard let target = request.target_id else { throw invalid("Provide a target_id from list_capture_targets.") }
            let image = try await capture(target)
            guard epoch == generation else { throw invalid("Screenshot automation was disabled during capture.") }
            let id = try store(image)
            return ["asset_id": id.uuidString, "width": image.width, "height": image.height]
        case "find_screenshot_text":
            let (_, asset) = try asset(for: request.asset_id)
            let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !query.isEmpty, query.count <= 200 else { throw invalid("Provide a search query of 1–200 characters.") }
            switch await OCR.recognizeLines(asset.image) {
            case .lines(let lines):
                let exact = lines.filter { $0.text.compare(query, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
                let matches = exact.isEmpty ? lines.filter { $0.text.range(of: query, options: [.caseInsensitive, .widthInsensitive]) != nil } : exact
                return ["matches": matches.prefix(50).map { Self.normalizedBox($0.bounds) }, "match_count": matches.count]
            case .failed:
                throw ScreenshotMCPError("ocr_failed", "Local text recognition failed. Try again or use explicit annotation coordinates.")
            }
        case "apply_annotations":
            let (id, original) = try asset(for: request.asset_id)
            guard let marks = request.annotations, !marks.isEmpty,
                  original.marks.count + marks.count <= 64 else { throw invalid("Provide annotations, up to 64 per screenshot.") }
            var asset = original
            for mark in marks {
                if mark.type == "crop" {
                    guard let box = mark.box, box.width > 0, box.height > 0 else { throw invalid("Crop requires a non-empty box.") }
                    let start = try normalizedPoint(.init(x: box.x, y: box.y), size: asset.image)
                    let end = try normalizedPoint(.init(x: box.x + box.width, y: box.y + box.height), size: asset.image)
                    let proposed = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                          width: abs(end.x - start.x), height: abs(end.y - start.y)).integral
                    let visible = asset.crop ?? CGRect(x: 0, y: 0, width: asset.image.width, height: asset.image.height)
                    let crop = proposed.intersection(visible)
                    guard !crop.isNull, crop.width >= 4, crop.height >= 4,
                          abs(crop.width - proposed.width) < 1, abs(crop.height - proposed.height) < 1 else {
                        throw invalid("Crop must stay inside the current image and be at least 4 pixels wide and high.")
                    }
                    asset.crop = crop
                } else {
                    asset.marks.append(try annotation(mark, image: asset.image, nextNumber: asset.nextNumber))
                    if mark.type == "number" { asset.nextNumber = max(asset.nextNumber + 1, (mark.number ?? 0) + 1) }
                }
            }
            assets[id] = asset
            var response: [String: Any] = ["asset_id": id.uuidString, "annotation_count": asset.marks.count]
            if let crop = asset.crop {
                response["crop"] = Self.normalizedBox(CGRect(x: crop.minX / CGFloat(asset.image.width),
                                                              y: crop.minY / CGFloat(asset.image.height),
                                                              width: crop.width / CGFloat(asset.image.width),
                                                              height: crop.height / CGFloat(asset.image.height)))
            }
            return response
        case "preview_screenshot":
            guard AppSettings.shared.screenshotMCPPreviews else {
                throw ScreenshotMCPError("preview_disabled", "Allow screenshot previews in Sakura-Cap Settings → General to return an image to the MCP client.")
            }
            let (_, asset) = try asset(for: request.asset_id)
            let image = try render(asset)
            let scale = min(1, 960 / Double(max(image.width, image.height)))
            let width = max(1, Int(Double(image.width) * scale))
            let height = max(1, Int(Double(image.height) * scale))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw renderError() }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let thumbnail = context.makeImage(),
                  let data = NSBitmapImageRep(cgImage: thumbnail).representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else {
                throw renderError()
            }
            return ["width": width, "height": height, "image_base64": data.base64EncodedString()]
        case "export_screenshot":
            let (id, asset) = try asset(for: request.asset_id)
            let directory = AppSettings.shared.outputDirectory
            var isDirectory: ObjCBool = false
            guard let directory, FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue, FileManager.default.isWritableFile(atPath: directory.path) else {
                throw ScreenshotMCPError("output_directory_required", "Choose a writable output folder in Sakura-Cap Settings → General.")
            }
            let filename = try exportName(request.filename)
            guard let data = NSBitmapImageRep(cgImage: try render(asset)).representation(using: .png, properties: [:]) else {
                throw renderError()
            }
            do {
                let url = try FileName.write(data, to: directory.appendingPathComponent(filename))
                return ["asset_id": id.uuidString, "path": url.path, "width": asset.image.width, "height": asset.image.height]
            } catch {
                throw ScreenshotMCPError("export_failed", "Could not save the PNG in Sakura-Cap’s output folder.")
            }
        case "trim_video":
            return try await trimVideo(request)
        case "open_video":
            return try await openVideo(request)
        case "inspect_video":
            return try await inspectVideo(request)
        case "transcribe_video":
            return try await transcribeVideo(request)
        case "render_video":
            return try await renderVideo(request)
        case "join_videos":
            return try await joinVideos(request)
        default:
            throw invalid("Unknown screenshot command.")
        }
    }

    private func startRecording(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard #available(macOS 14.0, *) else {
            throw ScreenshotMCPError("unsupported_os", "MCP recording requires macOS 14 or later.")
        }
        guard let controller = recordingController else { throw ScreenshotMCPError("app_unavailable", "The recorder is not attached.") }
        guard controller.state == .idle, activeRecordingID == nil, !preparingRecordingRequest else {
            throw ScreenshotMCPError("recorder_busy", "Sakura-Cap is already recording or preparing a recording.")
        }
        guard let targetID = request.target_id else { throw invalid("Provide a window:, display:, display:all, or region target.") }
        let seconds = request.duration_seconds
        if let seconds, (!seconds.isFinite || seconds < 1 || seconds > Self.maxRecordingDuration) {
            throw invalid("duration_seconds must be between 1 and 14400 seconds; omit it for manual stop.")
        }
        let directory = try writableOutputDirectory()
        let epoch = generation
        let settings = controller.settings
        // Snapshot defaults before awaiting target enumeration. None of these are written back.
        let fileNamePattern = settings.fileNamePattern
        let codec = settings.codec, quality = settings.quality, bitrate = settings.customBitrateMbps
        let fps = settings.fps, resolution = settings.outputResolution, colorSpace = settings.colorSpace
        let microphoneDeviceID = settings.microphoneDeviceID, cameraDeviceID = settings.cameraPiPDeviceID
        let cameraSize = settings.cameraPiPSize, cameraCorner = settings.cameraPiPCorner
        preparingRecordingRequest = true
        defer { preparingRecordingRequest = false }
        let content = try await shareableContent()
        guard epoch == generation else {
            throw ScreenshotMCPError("automation_disabled", "External MCP Tools were disabled while preparing the recording.")
        }
        guard controller.state == .idle, activeRecordingID == nil else {
            throw ScreenshotMCPError("recorder_busy", "Sakura-Cap is already recording or preparing a recording.")
        }
        let (target, name) = try recordingTarget(targetID, request: request, content: content)
        var configuration = AutomationRecordingConfiguration(
            target: target, outputDirectory: directory, fileNamePattern: fileNamePattern, durationLimit: seconds,
            microphoneDeviceID: microphoneDeviceID, cameraDeviceID: cameraDeviceID,
            cameraSize: cameraSize, cameraCorner: cameraCorner, codec: codec, quality: quality,
            customBitrateMbps: bitrate, fps: fps, outputResolution: resolution, colorSpace: colorSpace)
        try applyRecordingOverrides(request, configuration: &configuration)

        let id = UUID()
        guard controller.startForAutomation(configuration, completion: { [weak self] files, elapsed, error in
            self?.recordingDidFinish(id, files: files, elapsed: elapsed, error: error)
        }) else {
            throw ScreenshotMCPError("recorder_busy", "Sakura-Cap is already recording or preparing a recording.")
        }
        recordingJobs[id] = RecordingJob(targetName: name)
        activeRecordingID = id
        var result: [String: Any] = ["recording_id": id.uuidString, "state": "preparing", "target": name]
        if let seconds { result["duration_limit_seconds"] = seconds }
        return result
    }

    private func setRecordingPaused(_ request: ScreenshotMCPRequest, paused: Bool) throws -> [String: Any] {
        guard let id = request.recording_id, recordingJobs[id] != nil else { throw recordingMissing() }
        guard activeRecordingID == id, let controller = recordingController, controller.state == .recording else {
            throw ScreenshotMCPError("recording_not_active", "The recording is not active.")
        }
        if controller.isPaused != paused { controller.togglePause() }
        return try recordingStatus(request)
    }

    private func applyRecordingOverrides(_ request: ScreenshotMCPRequest, configuration: inout AutomationRecordingConfiguration) throws {
        configuration.countdown = request.countdown ?? false
        configuration.systemAudio = request.system_audio ?? false
        configuration.microphone = request.microphone ?? false
        if let deviceID = request.microphone_device_id {
            guard deviceID.utf8.count <= 200,
                  deviceID.isEmpty || CaptureDevices.microphones().contains(where: { $0.uniqueID == deviceID }) else {
                throw invalid("microphone_device_id must identify an available microphone.")
            }
            configuration.microphoneDeviceID = deviceID
        }
        configuration.clickIndicators = request.click_indicators ?? false
        configuration.keyDisplay = request.key_display ?? false
        configuration.cameraPiP = request.camera_pip ?? false
        if let deviceID = request.camera_device_id {
            guard deviceID.utf8.count <= 200,
                  deviceID.isEmpty || CaptureDevices.cameras().contains(where: { $0.uniqueID == deviceID }) else {
                throw invalid("camera_device_id must identify an available camera.")
            }
            configuration.cameraDeviceID = deviceID
        }
        if let value = request.camera_size {
            guard value.isFinite, (8...40).contains(value) else { throw invalid("camera_size must be between 8 and 40 percent.") }
            configuration.cameraSize = value
        }
        if let value = request.camera_corner {
            guard let corner = PiPCorner(rawValue: value) else { throw invalid("camera_corner must be a supported corner.") }
            configuration.cameraCorner = corner
        }
        configuration.cameraMirror = request.camera_mirror ?? true
        configuration.showFPSOverlay = request.show_fps_overlay ?? false
        configuration.soundCues = request.sound_cues ?? false
        if let value = request.codec {
            guard let parsed = VideoCodec(rawValue: value) else { throw invalid("codec must be h264 or hevc.") }
            configuration.codec = parsed
        }
        if let value = request.quality {
            guard let parsed = VideoQuality(rawValue: value) else { throw invalid("quality must be high, medium, low, or custom.") }
            configuration.quality = parsed
        }
        if let value = request.custom_bitrate_mbps {
            guard value.isFinite, (2...80).contains(value) else { throw invalid("custom_bitrate_mbps must be between 2 and 80.") }
            configuration.customBitrateMbps = value
        }
        if let value = request.fps {
            guard let parsed = FPSOption(rawValue: value) else { throw invalid("fps must be 30 or 60.") }
            configuration.fps = parsed
        }
        if let value = request.resolution {
            guard let parsed = OutputResolution(rawValue: value) else { throw invalid("resolution must be native, p1080, or p720.") }
            configuration.outputResolution = parsed
        }
        if let value = request.color_space {
            guard let parsed = ColorSpaceOption(rawValue: value) else { throw invalid("color_space must be sRGB or displayP3.") }
            configuration.colorSpace = parsed
        }
        configuration.showCursor = request.show_cursor ?? true
    }

    private func recordingTarget(_ target: String, request: ScreenshotMCPRequest, content: SCShareableContent)
        throws -> (AutomationRecordingConfiguration.Target, String) {
        if let allDisplays = request.all_displays, allDisplays != (target == "display:all") {
            throw invalid("all_displays must agree with target_id; use display:all to record every display.")
        }
        if target == "display:all" {
            guard request.region == nil else { throw invalid("region is only valid with a region target_id.") }
            return (.allDisplays, "All displays")
        }
        let parts = target.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UInt32(parts[1]), id > 0 else {
            throw invalid("target_id must identify a listed window/display, display:all, or region:<display id> with region details.")
        }
        guard request.region == nil || parts[0] == "region" else {
            throw invalid("region is only valid with a region target_id.")
        }
        switch parts[0] {
        case "window":
            guard let window = windows(content).first(where: { $0.windowID == id }) else {
                throw ScreenshotMCPError("target_missing", "The selected window is unavailable. List capture targets again.")
            }
            let name = window.title ?? window.owningApplication?.applicationName ?? "Window"
            return (.window(SCContentFilter(desktopIndependentWindow: window), name: name, frame: window.frame), name)
        case "display", "region":
            if parts[0] == "region", request.region?.display_id != id {
                throw invalid("region.display_id must match the display ID in target_id.")
            }
            guard let display = content.displays.first(where: { $0.displayID == id }), CGDisplayIsActive(id) != 0 else {
                throw ScreenshotMCPError("target_missing", "The selected display is unavailable. List capture targets again.")
            }
            let name = NSScreen.screens.first(where: { $0.displayID == id })?.localizedName ?? "Display \(id)"
            if parts[0] == "display" { return (.display(id), name) }
            guard let region = request.region,
                  [region.x, region.y, region.width, region.height].allSatisfy(\.isFinite),
                  region.x >= 0, region.y >= 0, region.width >= 24, region.height >= 24,
                  region.x + region.width <= Double(display.width), region.y + region.height <= Double(display.height) else {
                throw invalid("region needs a 24pt-or-larger rectangle fully inside the specified display.")
            }
            let rect = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
            return (.region(id, rect), "Region on \(name)")
        default:
            throw invalid("Unknown recording target type.")
        }
    }

    private func recordingMissing() -> ScreenshotMCPError {
        ScreenshotMCPError("recording_missing", "The recording ID is unavailable.")
    }

    private func recordingStatus(_ request: ScreenshotMCPRequest) throws -> [String: Any] {
        guard let id = request.recording_id, recordingJobs[id] != nil else { throw recordingMissing() }
        updateRecordingState(id)
        guard let job = recordingJobs[id] else { throw recordingMissing() }
        var result: [String: Any] = ["recording_id": id.uuidString, "state": job.state, "target": job.targetName,
                                     "elapsed_seconds": job.elapsedSeconds, "is_paused": job.state == "paused",
                                     "video_ids": job.videoIDs.map(\.uuidString)]
        if let videoID = job.videoIDs.first {
            result["video_id"] = videoID.uuidString
            result["path"] = videos[videoID]?.url.path
            result["paths"] = job.videoIDs.compactMap { videos[$0]?.url.path }
        }
        if let error = job.error { result["error"] = error }
        return result
    }

    private func stopRecording(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard let id = request.recording_id, recordingJobs[id] != nil else { throw recordingMissing() }
        if activeRecordingID == id { recordingController?.stop() }
        // Wait on this specific job, not the global recorder, which may start a native session.
        while let job = recordingJobs[id], job.state != "completed", job.state != "failed" {
            try await Task.sleep(for: .milliseconds(50))
        }
        return try recordingStatus(request)
    }

    private func recordingDidFinish(_ id: UUID, files: [URL], elapsed: TimeInterval, error: String?) {
        guard activeRecordingID == id, var job = recordingJobs[id] else { return }
        activeRecordingID = nil
        job.elapsedSeconds = elapsed
        if files.isEmpty {
            job.state = "failed"
            job.error = error ?? "No video file was produced. Recording may have been canceled before it started."
            recordingJobs[id] = job
            return
        }
        job.state = "finalizing"
        recordingJobs[id] = job
        let epoch = generation
        Task { [weak self] in
            var finalized: [VideoAsset] = []
            for url in files {
                let duration = (try? await AVURLAsset(url: url).load(.duration)).map(CMTimeGetSeconds) ?? 0
                finalized.append(VideoAsset(id: UUID(), url: url, duration: duration.isFinite ? duration : 0))
            }
            guard let self, self.generation == epoch, var current = self.recordingJobs[id] else { return }
            for asset in finalized {
                self.videos[asset.id] = asset
                self.videoOrder.append(asset.id)
            }
            while self.videoOrder.count > 32 { self.videos.removeValue(forKey: self.videoOrder.removeFirst()) }
            current.videoIDs = finalized.map(\.id)
            current.state = "completed"
            self.recordingJobs[id] = current
        }
    }

    private func updateRecordingState(_ id: UUID) {
        guard activeRecordingID == id, var job = recordingJobs[id], let controller = recordingController else { return }
        switch controller.state {
        case .idle, .finalizing: job.state = "finalizing"
        case .ready, .preparing, .countdown: job.state = "preparing"
        case .recording: job.state = controller.isPaused ? "paused" : "recording"
        }
        job.elapsedSeconds = controller.elapsed
        recordingJobs[id] = job
    }

    private func trimVideo(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard let id = request.video_id, let source = videos[id] else {
            throw ScreenshotMCPError("video_missing", "The video ID is unavailable. Record a video first.")
        }
        guard let start = request.source_start, let end = request.source_end,
              start.isFinite, end.isFinite, start >= 0, end > start, end <= source.duration,
              end - start >= 0.1 else { throw invalid("Provide a valid source_start/source_end range within the video, at least 0.1 seconds.") }
        let edit = WorkbenchMCPEdit(format: .mp4, clips: [.init(start: start, end: end)])
        let filename = request.filename ?? source.url.deletingPathExtension().lastPathComponent + " - Trimmed"
        var result = try await renderVideo(id: id, source: source, edit: edit, filename: filename)
        result["source_start"] = start
        result["source_end"] = end
        return result
    }

    private func openVideo(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard let requested = request.filename else { throw invalid("Provide filename as a basename in Sakura-Cap’s output folder.") }
        let name = try managedVideoBasename(requested)
        let directory = try writableOutputDirectory()
        let candidate = directory.appendingPathComponent(name, isDirectory: false)
        let epoch = generation
        let duration = try await loadVideoDuration(candidate)
        guard epoch == generation else { throw ScreenshotMCPError("mcp_disabled", "The MCP session changed while opening the video.") }
        let id = registerVideo(candidate, duration: duration)
        return ["video_id": id.uuidString, "path": candidate.path, "duration_seconds": duration]
    }

    private func inspectVideo(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard let id = request.video_id, let video = videos[id] else {
            throw ScreenshotMCPError("video_missing", "The video ID is unavailable. Record or open a video first.")
        }
        try requireRegularVideoFile(video.url)
        let asset = AVURLAsset(url: video.url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else {
            throw ScreenshotMCPError("video_invalid", "The selected file has no valid media duration.")
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        var result: [String: Any] = ["video_id": id.uuidString, "path": video.url.path,
                                     "duration_seconds": duration, "audio_track_count": audioTracks.count,
                                     "video_track_count": videoTracks.count]
        if let track = videoTracks.first {
            let natural = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let size = CGRect(origin: .zero, size: natural).applying(transform).standardized
            result["width"] = abs(size.width)
            result["height"] = abs(size.height)
        }
        return result
    }

    private func joinVideos(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard let inputs = request.segments, (2...32).contains(inputs.count) else {
            throw invalid("Provide 2–32 ordered segments from registered videos.")
        }
        let segments = try inputs.map { input in
            guard let source = videos[input.video_id] else {
                throw ScreenshotMCPError("video_missing", "A segment video ID is unavailable. Open or record that video first.")
            }
            try requireRegularVideoFile(source.url)
            let start = input.start ?? 0
            let end = input.end ?? source.duration
            guard start.isFinite, end.isFinite, start >= 0, end <= source.duration, end - start >= 0.05 else {
                throw invalid("Each segment needs a range of at least 0.05 seconds within its source.")
            }
            return WorkbenchMCPJoin.Segment(url: source.url, start: start, end: end)
        }
        let epoch = generation
        let directory = try writableOutputDirectory()
        let name = try mediaExportName(request.filename ?? "Joined Videos", extension: "mp4")
        let staging = try createMediaStaging(in: directory)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            let staged = try await WorkbenchMCPJoin.export(segments: segments, stagingDirectory: staging)
            let duration = try await loadVideoDuration(staged)
            let output = try commitMedia(staged, epoch: epoch, directory: directory, name: name)
            return ["video_id": registerVideo(output, duration: duration).uuidString,
                    "path": output.path, "duration_seconds": duration]
        } catch let error as ScreenshotMCPError { throw error }
        catch { throw ScreenshotMCPError("export_failed", "Could not join the selected video segments. \(error.localizedDescription)") }
    }

    private func transcribeVideo(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard let id = request.video_id, let source = videos[id] else {
            throw ScreenshotMCPError("video_missing", "The video ID is unavailable. Record or open a video first.")
        }
        try requireRegularVideoFile(source.url)
        let locale: Locale
        if let tag = request.locale {
            guard tag.utf8.count <= 64,
                  tag.range(of: #"\A[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*\z"#, options: .regularExpression) != nil else {
                throw invalid("Provide a speech locale using a BCP 47 language tag, such as en-US.")
            }
            locale = Locale(identifier: tag)
        } else {
            locale = .current
        }
        let epoch = generation
        do {
            let transcript = try await SubtitleTranscriber.recognizeSourceVideoOnDevice(source.url, locale: locale)
            guard epoch == generation else {
                throw ScreenshotMCPError("mcp_disabled", "The MCP session changed while transcribing the video.")
            }
            let cues: [[String: Any]] = transcript.cues.map { ["start": $0.start, "end": $0.end, "text": $0.text] }
            let result: [String: Any] = ["video_id": id.uuidString, "locale": transcript.locale, "cues": cues]
            let bytes = try JSONSerialization.data(withJSONObject: ["result": result]).count
            guard bytes < 2 * 1024 * 1024 else {
                throw ScreenshotMCPError("transcript_too_large", "The transcript exceeds the MCP response limit. Trim the video and transcribe the shorter clips.")
            }
            return result
        } catch let error as ScreenshotMCPError { throw error }
        catch SubtitleTranscriber.SourceVideoError.analyzerUnavailable {
            throw ScreenshotMCPError("transcription_unavailable", "On-device video transcription requires macOS 26 or later and hardware that supports SpeechTranscriber.")
        } catch SubtitleTranscriber.SourceVideoError.unsupportedLocale {
            throw ScreenshotMCPError("unsupported_locale", "The requested speech locale is unsupported. Specify a supported locale explicitly.")
        } catch SubtitleTranscriber.SourceVideoError.modelNotInstalled {
            throw ScreenshotMCPError("speech_model_not_installed", "The requested on-device speech model is not installed. Prepare it in the native Workbench before retrying.")
        } catch SubtitleTranscriber.SourceVideoError.noAudioTrack {
            throw ScreenshotMCPError("no_audio_track", "The source video has no audio track to transcribe.")
        } catch SubtitleTranscriber.SourceVideoError.invalidVideo {
            throw ScreenshotMCPError("video_invalid", "The selected file does not contain a usable video track.")
        } catch {
            throw ScreenshotMCPError("transcription_failed", "Could not transcribe the source video locally.")
        }
    }

    private func renderVideo(_ request: ScreenshotMCPRequest) async throws -> [String: Any] {
        guard let id = request.video_id, let source = videos[id], let edit = request.edit else {
            throw ScreenshotMCPError("video_missing", "Provide a valid video_id and edit document.")
        }
        return try await renderVideo(id: id, source: source, edit: edit, filename: request.filename)
    }

    private func renderVideo(id: UUID, source: VideoAsset, edit: WorkbenchMCPEdit, filename: String?) async throws -> [String: Any] {
        let epoch = generation
        try requireRegularVideoFile(source.url)
        let directory = try writableOutputDirectory()
        let fileExtension: String
        switch edit.format { case .mp4: fileExtension = "mp4"; case .gif: fileExtension = "gif"; case .frame: fileExtension = "png"; case .srt: fileExtension = "srt" }
        let defaultStem = source.url.deletingPathExtension().lastPathComponent + " - Edited"
        let finalName = try mediaExportName(filename ?? defaultStem, extension: fileExtension)
        let staging = try createMediaStaging(in: directory)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            let staged = try await WorkbenchMCPExport.export(edit, sourceURL: source.url, stagingDirectory: staging) { mark, size, index in
                try self.annotation(mark, size: size, nextNumber: index)
            }
            var duration: Double?
            if edit.format == .mp4 { duration = try await loadVideoDuration(staged) }
            let output = try commitMedia(staged, epoch: epoch, directory: directory, name: finalName)
            var result: [String: Any] = ["source_video_id": id.uuidString, "path": output.path, "format": edit.format.rawValue]
            if let duration {
                result["video_id"] = registerVideo(output, duration: duration).uuidString
                result["duration_seconds"] = duration
            }
            return result
        } catch let error as ScreenshotMCPError { throw error }
        catch WorkbenchMCPExport.ExportError.invalid(let message) { throw invalid(message) }
        catch {
            throw ScreenshotMCPError("export_failed", "Could not render the requested media. The source video was preserved.")
        }
    }

    private func createMediaStaging(in directory: URL) throws -> URL {
        let staging = directory.appendingPathComponent(".sakuracap-mcp-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            return staging
        } catch {
            throw ScreenshotMCPError("export_failed", "Could not create a private export directory.")
        }
    }

    private func commitMedia(_ staged: URL, epoch: Int, directory: URL, name: String) throws -> URL {
        guard epoch == generation else {
            throw ScreenshotMCPError("mcp_disabled", "The MCP session changed while rendering the video.")
        }
        try Task.checkCancellation()
        let output = FileName.availableURL(for: directory.appendingPathComponent(name))
        try FileManager.default.moveItem(at: staged, to: output)
        return output
    }

    private func requireRegularVideoFile(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw ScreenshotMCPError("video_missing", "The requested media is not a regular file.")
        }
    }

    private func loadVideoDuration(_ url: URL) async throws -> Double {
        try requireRegularVideoFile(url)
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0,
              let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
            throw ScreenshotMCPError("video_invalid", "The selected file does not contain a usable video track.")
        }
        return duration
    }

    private func registerVideo(_ url: URL, duration: Double) -> UUID {
        let id = UUID()
        videos[id] = VideoAsset(id: id, url: url, duration: duration)
        videoOrder.append(id)
        while videoOrder.count > 32 { videos.removeValue(forKey: videoOrder.removeFirst()) }
        return id
    }

    private func managedVideoBasename(_ requested: String) throws -> String {
        let ext = URL(fileURLWithPath: requested).pathExtension.lowercased()
        guard ["mp4", "mov", "m4v"].contains(ext), requested.utf8.count <= 180,
              !requested.hasPrefix("."), !requested.contains("/"), !requested.contains("\\"), !requested.contains(":"),
              !requested.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw invalid("Provide a plain video basename (MP4, MOV, or M4V) from the configured output folder.")
        }
        return requested
    }

    private func mediaExportName(_ requested: String, extension ext: String) throws -> String {
        let suffix = ".\(ext)"
        let stem = requested.lowercased().hasSuffix(suffix) ? String(requested.dropLast(suffix.count)) : requested
        guard !stem.isEmpty, !stem.hasPrefix("."), stem.utf8.count <= 180,
              !stem.contains("/"), !stem.contains("\\"), !stem.contains(":"),
              !stem.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw invalid("Provide a plain filename basename without a directory or leading dot.")
        }
        return stem + suffix
    }

    private func writableOutputDirectory() throws -> URL {
        guard let directory = AppSettings.shared.outputDirectory else {
            throw ScreenshotMCPError("output_directory_required", "Choose a writable output folder in Sakura-Cap Settings → General.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, FileManager.default.isWritableFile(atPath: directory.path) else {
            throw ScreenshotMCPError("output_directory_required", "The configured output folder is unavailable or not writable. Choose another folder in Sakura-Cap Settings → General.")
        }
        return directory
    }

    @available(macOS 14.0, *)
    private func shareableContent() async throws -> SCShareableContent {
        guard PermissionCenter.screenCaptureGranted() else {
            throw ScreenshotMCPError("screen_permission_required", "Allow Sakura-Cap in macOS Screen & System Audio Recording settings.")
        }
        do { return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
        catch { throw ScreenshotMCPError("capture_unavailable", "Could not list capturable windows and displays.") }
    }

    private func windows(_ content: SCShareableContent) -> [SCWindow] {
        content.windows.filter { window in
            window.windowLayer == 0 && window.isOnScreen && window.frame.width > 1 && window.frame.height > 1
                && window.owningApplication != nil && window.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier
        }
    }

    private func targets(_ content: SCShareableContent) -> [[String: Any]] {
        let screenTargets: [[String: Any]] = content.displays.map { display in
            let name = NSScreen.screens.first { $0.displayID == display.displayID }?.localizedName ?? "Display"
            return ["id": "display:\(display.displayID)", "kind": "display", "name": name]
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windowTargets: [[String: Any]] = windows(content).prefix(100).map { window in
            let title = (window.title ?? "").prefix(120)
            return ["id": "window:\(window.windowID)", "kind": "window", "name": String(title),
                    "app": window.owningApplication?.applicationName ?? "", "frontmost_app": window.owningApplication?.processID == frontPID]
        }
        return windowTargets + screenTargets
    }

    @available(macOS 14.0, *)
    private func capture(_ target: String) async throws -> CGImage {
        let content = try await shareableContent()
        let parts = target.split(separator: ":")
        guard parts.count == 2, let id = UInt32(parts[1]) else { throw invalid("Use a target_id from list_capture_targets.") }
        do {
            if parts[0] == "window", let window = windows(content).first(where: { $0.windowID == id }) {
                return try await ScreenshotController.shared.captureImage(windowFilter: SCContentFilter(desktopIndependentWindow: window))
            }
            if parts[0] == "display", content.displays.contains(where: { $0.displayID == id }) {
                return try await ScreenshotController.shared.captureImage(displayID: id, region: nil)
            }
        } catch {
            throw ScreenshotMCPError("capture_failed", "Could not capture the selected target. Check that it is still on screen.")
        }
        throw ScreenshotMCPError("target_missing", "The selected window or display is unavailable. List the targets again.")
    }

    func store(_ image: CGImage) throws -> UUID {
        guard image.width * image.height <= Self.pixelBudget else {
            throw ScreenshotMCPError("image_too_large", "Capture a smaller window or display.")
        }
        let id = UUID()
        assets[id] = Asset(image: image)
        order.append(id)
        while order.count > 8 || assets.values.reduce(0, { $0 + $1.image.width * $1.image.height }) > Self.pixelBudget {
            assets.removeValue(forKey: order.removeFirst())
        }
        return id
    }

    private func asset(for id: UUID?) throws -> (UUID, Asset) {
        guard let id, let asset = assets[id] else {
            throw ScreenshotMCPError("asset_missing", "The screenshot is unavailable. Capture it again.")
        }
        return (id, asset)
    }

    private func annotation(_ mark: ScreenshotMCPRequest.Mark, image: CGImage, nextNumber: Int) throws -> Annotation {
        try annotation(mark, size: CGSize(width: image.width, height: image.height), nextNumber: nextNumber)
    }

    private func annotation(_ mark: ScreenshotMCPRequest.Mark, size: CGSize, nextNumber: Int) throws -> Annotation {
        guard size.width > 0, size.height > 0 else { throw invalid("Annotation canvas dimensions must be positive.") }
        func point(_ value: ScreenshotMCPRequest.Point?) throws -> CGPoint {
            guard let value else { throw invalid("This annotation needs a point or box.") }
            return try normalizedPoint(value, canvasSize: size)
        }
        let color = try annotationColor(mark.color, type: mark.type)
        let width = CGFloat(min(64, max(1, mark.line_width ?? Double(size.width / 300))))
        switch mark.type {
        case "rectangle", "cover", "ellipse":
            let (start, end) = try points(for: mark.box, canvasSize: size)
            return Annotation(tool: mark.type == "ellipse" ? .ellipse : .rectangle, points: [start, end], color: color,
                              lineWidth: width, isFilled: mark.type == "cover" || (mark.filled ?? false))
        case "arrow":
            let start = try point(mark.from), end = try point(mark.to)
            guard start != end else { throw invalid("Arrow endpoints must be different.") }
            return Annotation(tool: .arrow, points: [start, end], color: color, lineWidth: width)
        case "pen":
            guard let values = mark.points, (2...256).contains(values.count) else {
                throw invalid("Pen requires 2–256 normalized points.")
            }
            return Annotation(tool: .pen, points: try values.map { try normalizedPoint($0, canvasSize: size) }, color: color, lineWidth: width)
        case "text":
            guard let text = mark.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 200 else {
                throw invalid("Provide annotation text of 1–200 characters.")
            }
            let fontSize = CGFloat(min(112, max(8, mark.font_size ?? min(80, max(17, size.width / 55)))))
            let textWidth: CGFloat?
            if let requestedWidth = mark.text_width {
                guard requestedWidth.isFinite, requestedWidth > 0, requestedWidth <= 1 else {
                    throw invalid("text_width must be between 0 and 1 of the screenshot width.")
                }
                textWidth = CGFloat(requestedWidth) * size.width
            } else {
                textWidth = nil
            }
            return Annotation(tool: .text, points: [try point(mark.at)], text: text, textWidth: textWidth,
                              fontSize: fontSize, color: color, lineWidth: width)
        case "number":
            let number = mark.number ?? nextNumber
            guard (1...999).contains(number) else { throw invalid("Number labels must be between 1 and 999.") }
            return Annotation(tool: .number, points: [try point(mark.at)], text: String(number), color: color, lineWidth: width)
        case "mosaic":
            let (start, end) = try points(for: mark.box, canvasSize: size)
            let style: MosaicStyle
            switch mark.style ?? "pixelate" {
            case "pixelate": style = .pixelate
            case "blur": style = .blur
            case "hexagon": style = .hexagon
            default: throw invalid("Mosaic style must be pixelate, blur or hexagon.")
            }
            let strength = CGFloat(min(10, max(1, mark.strength ?? 4)))
            return Annotation(tool: .mosaic, points: [start, end], text: "", color: color,
                              mosaicStyle: style, mosaicStrength: strength, lineWidth: width)
        case "magnifier":
            let (start, end) = try points(for: mark.box, canvasSize: size)
            guard min(abs(end.x - start.x), abs(end.y - start.y)) >= 4 else {
                throw invalid("The magnifier must be at least 4 pixels wide and high.")
            }
            return Annotation(tool: .magnifier, points: [start, end], color: color, lineWidth: width)
        default:
            throw invalid("Use pen, arrow, rectangle, ellipse, text, number, mosaic, magnifier, crop or cover.")
        }
    }

    private func normalizedPoint(_ point: ScreenshotMCPRequest.Point, size image: CGImage) throws -> CGPoint {
        try normalizedPoint(point, canvasSize: CGSize(width: image.width, height: image.height))
    }

    private func normalizedPoint(_ point: ScreenshotMCPRequest.Point, canvasSize: CGSize) throws -> CGPoint {
        guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else {
            throw invalid("Annotation points must be normalized to 0–1 with a top-left origin.")
        }
        return CGPoint(x: point.x * canvasSize.width, y: point.y * canvasSize.height)
    }

    private func points(for box: ScreenshotMCPRequest.Box?, size image: CGImage) throws -> (CGPoint, CGPoint) {
        try points(for: box, canvasSize: CGSize(width: image.width, height: image.height))
    }

    private func points(for box: ScreenshotMCPRequest.Box?, canvasSize: CGSize) throws -> (CGPoint, CGPoint) {
        guard let box, box.x.isFinite, box.y.isFinite, box.width.isFinite, box.height.isFinite,
              box.width > 0, box.height > 0,
              (0...1).contains(box.x), (0...1).contains(box.y),
              box.width <= 1 - box.x, box.height <= 1 - box.y else {
            throw invalid("Provide a non-empty normalized box fully inside the image.")
        }
        return (try normalizedPoint(.init(x: box.x, y: box.y), canvasSize: canvasSize),
                try normalizedPoint(.init(x: box.x + box.width, y: box.y + box.height), canvasSize: canvasSize))
    }

    private func annotationColor(_ hex: String?, type: String) throws -> NSColor {
        guard let hex else { return type == "cover" ? .black : NSColor(srgbRed: 0.93, green: 0.16, blue: 0.25, alpha: 1) }
        guard hex.count == 7, hex.hasPrefix("#"), let rgb = UInt32(hex.dropFirst(), radix: 16), rgb <= 0xFFFFFF else {
            throw invalid("Use #RRGGBB for annotation color.")
        }
        return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    private func render(_ asset: Asset) throws -> CGImage {
        guard !asset.marks.isEmpty || asset.crop != nil else { return asset.image }
        let canvas = AnnotationCanvas(frame: CGRect(x: 0, y: 0, width: asset.image.width, height: asset.image.height))
        canvas.baseImage = asset.image
        canvas.loadAnnotations(asset.marks)
        if let crop = asset.crop {
            canvas.usesExportCrop = true
            canvas.exportRegion = crop
        }
        guard let image = canvas.renderedImage() else { throw renderError() }
        return image
    }

    private func exportName(_ requested: String?) throws -> String {
        guard let requested else { return FileName.make(ext: "png") }
        let stem = requested.lowercased().hasSuffix(".png") ? String(requested.dropLast(4)) : requested
        guard !stem.hasPrefix("."), !stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              stem.utf8.count <= 180, !stem.contains("/"), !stem.contains("\\"), !stem.contains(":"),
              !stem.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw invalid("Provide a simple filename, without a directory or leading dot.")
        }
        return stem + ".png"
    }

    private static func normalizedBox(_ rect: CGRect) -> [String: Double] {
        let x = min(max(rect.minX, 0), 1)
        let y = min(max(rect.minY, 0), 1)
        return ["x": x, "y": y, "width": max(0, min(rect.maxX, 1) - x), "height": max(0, min(rect.maxY, 1) - y)]
    }

    private func invalid(_ message: String) -> ScreenshotMCPError { .init("invalid_arguments", message) }
    private func renderError() -> ScreenshotMCPError { .init("render_failed", "Could not render the screenshot.") }
}
