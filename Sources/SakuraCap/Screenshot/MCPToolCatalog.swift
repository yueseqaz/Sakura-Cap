// [INPUT]: 依赖 Foundation。
// [OUTPUT]: 提供 --mcp 模式暴露给外部客户端的全部工具描述与 JSON Schema。
// [POS]: MCP 工具清单的唯一定义处，与 ScreenshotMCPService 的 method 一一对应。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import Foundation

extension MCPServer {
    static let toolDescriptors: [MCPJSON] = buildTools()
    static let toolNames: Set<String> = Set(toolDescriptors.compactMap { $0["name"] as? String })

    private static func object(_ properties: MCPJSON, _ required: [String] = []) -> MCPJSON {
        var result: MCPJSON = ["type": "object", "properties": properties, "additionalProperties": false]
        if !required.isEmpty { result["required"] = required }
        return result
    }

    private static func tool(_ name: String, _ description: String, _ schema: MCPJSON, readOnly: Bool) -> MCPJSON {
        [
            "name": name,
            "description": description,
            "inputSchema": schema,
            "annotations": [
                "readOnlyHint": readOnly,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false,
            ],
        ]
    }

    private static func buildTools() -> [MCPJSON] {
        let asset: MCPJSON = ["type": "string", "description": "Asset ID returned by take_screenshot"]
        let recordingID: MCPJSON = ["type": "string", "description": "Recording ID returned by start_recording"]
        let videoID: MCPJSON = ["type": "string", "description": "Video ID returned by open_video, a completed recording, or an MP4 export"]
        let pos: MCPJSON = ["type": "number", "minimum": 0, "maximum": 1]
        let point = object(["x": pos, "y": pos], ["x", "y"])
        let box = object(["x": pos, "y": pos, "width": pos, "height": pos], ["x", "y", "width", "height"])
        let color: MCPJSON = ["type": "string", "pattern": "^#[0-9a-fA-F]{6}$"]
        let lineWidth: MCPJSON = ["type": "number", "minimum": 1, "maximum": 64]
        let filled: MCPJSON = ["type": "boolean"]
        let fontSize: MCPJSON = ["type": "number", "minimum": 8, "maximum": 112]
        let textWidth: MCPJSON = ["type": "number", "exclusiveMinimum": 0, "maximum": 1]

        func boxMark(_ kind: String, _ extra: MCPJSON = [:]) -> MCPJSON {
            var properties: MCPJSON = [
                "type": ["const": kind],
                "box": box,
                "color": color,
                "line_width": lineWidth,
            ]
            for (key, value) in extra { properties[key] = value }
            return object(properties, ["type", "box"])
        }

        let marks: MCPJSON = ["oneOf": [
            boxMark("rectangle", ["filled": filled]),
            boxMark("ellipse", ["filled": filled]),
            boxMark("cover"),
            boxMark("mosaic", [
                "style": ["type": "string", "enum": ["pixelate", "blur", "hexagon"]],
                "strength": ["type": "number", "minimum": 1, "maximum": 10],
            ]),
            boxMark("magnifier"),
            boxMark("crop"),
            object(["type": ["const": "arrow"], "from": point, "to": point,
                    "color": color, "line_width": lineWidth], ["type", "from", "to"]),
            object(["type": ["const": "pen"],
                    "points": ["type": "array", "minItems": 2, "maxItems": 256, "items": point],
                    "color": color, "line_width": lineWidth], ["type", "points"]),
            object(["type": ["const": "text"], "at": point,
                    "text": ["type": "string", "minLength": 1, "maxLength": 200],
                    "color": color, "line_width": lineWidth,
                    "font_size": fontSize, "text_width": textWidth], ["type", "at", "text"]),
            object(["type": ["const": "number"], "at": point,
                    "number": ["type": "integer", "minimum": 1, "maximum": 999],
                    "color": color], ["type", "at"]),
        ]]

        let region = object([
            "display_id": ["type": "integer", "minimum": 1],
            "x": ["type": "number", "minimum": 0],
            "y": ["type": "number", "minimum": 0],
            "width": ["type": "number", "exclusiveMinimum": 0],
            "height": ["type": "number", "exclusiveMinimum": 0],
        ], ["display_id", "x", "y", "width", "height"])

        let segment = object([
            "video_id": videoID,
            "start": ["type": "number", "minimum": 0],
            "end": ["type": "number", "exclusiveMinimum": 0],
        ], ["video_id"])

        let edit = object([
            "format": ["type": "string", "enum": ["mp4", "gif", "frame", "srt"]],
            "clips": ["type": "array", "maxItems": 500, "items": object([
                "start": ["type": "number", "minimum": 0],
                "end": ["type": "number", "exclusiveMinimum": 0],
                "gain": ["type": "number", "minimum": 0, "maximum": 2],
                "muted": ["type": "boolean"],
                "fadeIn": ["type": "number", "minimum": 0],
                "fadeOut": ["type": "number", "minimum": 0],
            ], ["start", "end"])],
            "lanes": ["type": "array", "maxItems": 32, "items": object([
                "trackIndex": ["type": "integer", "minimum": 0],
                "gain": ["type": "number", "minimum": 0, "maximum": 2],
                "muted": ["type": "boolean"],
            ], ["trackIndex"])],
            "gains": ["type": "array", "maxItems": 2048, "items": object([
                "trackIndex": ["type": "integer", "minimum": 0],
                "start": ["type": "number", "minimum": 0],
                "end": ["type": "number", "exclusiveMinimum": 0],
                "gain": ["type": "number", "minimum": 0, "maximum": 2],
            ], ["trackIndex", "start", "end", "gain"])],
            "focus": ["type": "array", "maxItems": 256, "items": object([
                "start": ["type": "number", "minimum": 0],
                "end": ["type": "number", "exclusiveMinimum": 0],
                "box": box,
                "zoom": ["type": "number", "minimum": 1, "maximum": 8],
            ], ["start", "end", "box"])],
            "annotations": ["type": "array", "maxItems": 64, "items": object([
                "start": ["type": "number", "minimum": 0],
                "end": ["type": "number", "exclusiveMinimum": 0],
                "mark": marks,
            ], ["start", "end", "mark"])],
            "watermark": object([
                "text": ["type": "string", "maxLength": 200],
                "position": ["type": "string", "enum": [
                    "topLeft", "topCenter", "topRight", "centerLeft", "center",
                    "centerRight", "bottomLeft", "bottomCenter", "bottomRight",
                ]],
                "opacity": ["type": "number", "minimum": 0, "maximum": 1],
            ], ["text"]),
            "subtitles": ["type": "array", "maxItems": 10000, "items": object([
                "start": ["type": "number", "minimum": 0],
                "end": ["type": "number", "exclusiveMinimum": 0],
                "text": ["type": "string", "maxLength": 500],
            ], ["start", "end", "text"])],
            "voiceover": [
                "type": "array", "maxItems": 64,
                "description": "Non-overlapping on-device system voice cues in edited timeline seconds. MP4 only.",
                "items": object([
                    "start": ["type": "number", "minimum": 0],
                    "end": ["type": "number", "exclusiveMinimum": 0],
                    "text": ["type": "string", "minLength": 1, "maxLength": 500],
                    "voiceID": ["type": "string", "maxLength": 200],
                    "rate": ["type": "number", "minimum": 0.6, "maximum": 1.8],
                ], ["start", "end", "text"]),
            ] as MCPJSON,
            "frameTime": ["type": "number", "minimum": 0],
            "gifFPS": ["type": "integer", "minimum": 1, "maximum": 24],
            "maxDimension": ["type": "integer", "minimum": 64, "maximum": 1920],
        ], ["format"])

        return [
            tool("list_capture_targets",
                 "List visible windows and displays. Use the target ID for capture. The frontmost_app flag identifies the active app, which may have multiple windows.",
                 object([:]), readOnly: true),
            tool("take_screenshot",
                 "Capture one window or display selected by the user. Returns an in-memory asset ID and pixel dimensions. Capture does not return image bytes.",
                 object(["target_id": ["type": "string", "pattern": "^(window|display):[0-9]+$"]], ["target_id"]),
                 readOnly: false),
            tool("find_screenshot_text",
                 "Search for a label using local OCR. Returns only boxes for matching lines, with exact matches preferred. Coordinates are normalized to 0–1 from the top-left of the image. Ask which one to use when there are multiple plausible matches.",
                 object(["asset_id": asset, "query": ["type": "string", "minLength": 1, "maxLength": 200]],
                        ["asset_id", "query"]),
                 readOnly: true),
            tool("apply_annotations",
                 "Append pen strokes, arrows, outline or filled rectangles and ellipses, text, numbered labels, pixelate/blur/hexagon mosaics, magnifiers, opaque covers, or crop the final image. Coordinates are normalized to 0–1 from the top-left of the original screenshot. Crop first when later marks should still use the original screenshot coordinates. Changes are rendered in preview and export.",
                 object(["asset_id": asset,
                         "annotations": ["type": "array", "minItems": 1, "maxItems": 64, "items": marks]],
                        ["asset_id", "annotations"]),
                 readOnly: false),
            tool("preview_screenshot",
                 "Return a JPEG thumbnail of the screenshot with its annotations, when preview sharing is enabled in Sakura-Cap. The MCP client may pass the image to its model.",
                 object(["asset_id": asset], ["asset_id"]),
                 readOnly: true),
            tool("export_screenshot",
                 "Save the screenshot and its annotations as a new PNG in Sakura-Cap’s configured output folder. Returns the full path. Filename is optional and must be a basename.",
                 object(["asset_id": asset, "filename": ["type": "string", "minLength": 1, "maxLength": 180]],
                        ["asset_id"]),
                 readOnly: false),
            tool("start_recording",
                 "Record a listed window or display, all displays, or a bounded region. Omit duration_seconds for manual stop; otherwise 1–14400 seconds. System audio and microphone default off. For region targets, region.display_id must match the target suffix; coordinates are display-local points from the upper left. Capture options apply only to this request. Camera/microphone require user-approved macOS permissions.",
                 object([
                     "target_id": ["type": "string", "pattern": "^(window:[0-9]+|display:[0-9]+|display:all|region:[0-9]+)$"],
                     "region": region,
                     "duration_seconds": ["type": "number", "minimum": 1, "maximum": 14400],
                     "system_audio": ["type": "boolean"],
                     "microphone": ["type": "boolean"],
                     "microphone_device_id": ["type": "string", "maxLength": 200],
                     "codec": ["type": "string", "enum": ["h264", "hevc"]],
                     "quality": ["type": "string", "enum": ["high", "medium", "low", "custom"]],
                     "custom_bitrate_mbps": ["type": "number", "minimum": 2, "maximum": 80],
                     "fps": ["type": "integer", "enum": [30, 60]],
                     "resolution": ["type": "string", "enum": ["native", "p1080", "p720"]],
                     "color_space": ["type": "string", "enum": ["sRGB", "displayP3"]],
                     "show_cursor": ["type": "boolean"],
                     "countdown": ["type": "boolean"],
                     "click_indicators": ["type": "boolean"],
                     "key_display": ["type": "boolean"],
                     "camera_pip": ["type": "boolean"],
                     "camera_device_id": ["type": "string", "maxLength": 200],
                     "camera_size": ["type": "number", "minimum": 8, "maximum": 40],
                     "camera_corner": ["type": "string", "enum": ["topLeft", "topRight", "bottomLeft", "bottomRight"]],
                     "camera_mirror": ["type": "boolean"],
                     "show_fps_overlay": ["type": "boolean"],
                     "sound_cues": ["type": "boolean"],
                     "all_displays": ["type": "boolean"],
                 ], ["target_id"]),
                 readOnly: false),
            tool("recording_status",
                 "Poll recording lifecycle and elapsed active time. Includes paused state and each finalized video ID/path (multi-display may produce multiple files).",
                 object(["recording_id": recordingID], ["recording_id"]),
                 readOnly: true),
            tool("pause_recording",
                 "Pause an active MCP recording. Paused time does not count toward the optional duration limit.",
                 object(["recording_id": recordingID], ["recording_id"]),
                 readOnly: false),
            tool("resume_recording",
                 "Resume a paused MCP recording.",
                 object(["recording_id": recordingID], ["recording_id"]),
                 readOnly: false),
            tool("stop_recording",
                 "Stop a recording and wait until all MP4 files are finalized. Original recordings are kept.",
                 object(["recording_id": recordingID], ["recording_id"]),
                 readOnly: false),
            tool("trim_video",
                 "Backward-compatible single-range non-destructive MP4 export. For full Workbench edits use render_video.",
                 object([
                     "video_id": videoID,
                     "source_start": ["type": "number", "minimum": 0],
                     "source_end": ["type": "number", "exclusiveMinimum": 0],
                     "filename": ["type": "string", "minLength": 1, "maxLength": 180],
                 ], ["video_id", "source_start", "source_end"]),
                 readOnly: false),
            tool("open_video",
                 "Open a basename-only MP4/MOV/M4V inside Sakura-Cap’s configured output folder as an MCP video asset. Arbitrary paths are never accepted.",
                 object(["filename": ["type": "string", "minLength": 5, "maxLength": 180]], ["filename"]),
                 readOnly: false),
            tool("inspect_video",
                 "Inspect duration, dimensions, and track counts of a managed video asset.",
                 object(["video_id": videoID], ["video_id"]),
                 readOnly: true),
            tool("transcribe_video",
                 "Transcribe a registered video's audio on this Mac and return subtitle cues in source seconds. Requires macOS 26 or later and an installed on-device speech model for the requested language. Audio stays on this Mac.",
                 object(["video_id": videoID,
                         "locale": ["type": "string", "minLength": 2, "maxLength": 64,
                                    "description": "Speech language tag, for example zh-Hans, en-US or ja-JP. Defaults to the system locale."]],
                        ["video_id"]),
                 readOnly: true),
            tool("join_videos",
                 "Join ranges from registered videos in order into a new MP4. Omit start or end to use the asset boundary. Each segment is fitted to the first video's oriented canvas. Returns a video ID for further editing.",
                 object(["segments": ["type": "array", "minItems": 2, "maxItems": 32, "items": segment],
                         "filename": ["type": "string", "minLength": 1, "maxLength": 180]],
                        ["segments"]),
                 readOnly: false),
            tool("render_video",
                 "Render a declarative, non-destructive Workbench edit: ordered multi-clip trim/split/reorder/delete, per-clip and per-lane audio gain/mute/fades, local gain ranges, focus zoom, timed annotations and mosaic, watermark, subtitles, and MP4/GIF/PNG-frame/SRT export. Clip/focus/annotation/gain times use source seconds; subtitle and frame times use edited timeline seconds. Source is never modified/deleted.",
                 object(["video_id": videoID, "edit": edit,
                         "filename": ["type": "string", "minLength": 1, "maxLength": 180]],
                        ["video_id", "edit"]),
                 readOnly: false),
        ]
    }
}
