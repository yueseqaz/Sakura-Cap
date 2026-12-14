// [INPUT]: Local MCP stdio requests from an external client.
// [OUTPUT]: Screenshot, recording, and video-editing results fetched from the running Sakura-Cap app.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type schema = map[string]any

func object(properties schema, required ...string) schema {
	result := schema{"type": "object", "properties": properties, "additionalProperties": false}
	if len(required) > 0 {
		result["required"] = required
	}
	return result
}

func newServer(socket string) *mcp.Server {
	server := mcp.NewServer(&mcp.Implementation{Name: "sakura-cap", Version: "0.1.0"}, nil)
	add := func(name, description string, input schema, readOnly bool) {
		server.AddTool(&mcp.Tool{
			Name: name, Description: description, InputSchema: input,
			Annotations: &mcp.ToolAnnotations{
				ReadOnlyHint: readOnly, DestructiveHint: new(bool), OpenWorldHint: new(bool),
			},
		}, func(ctx context.Context, request *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
			return call(ctx, socket, name, request.Params.Arguments), nil
		})
	}
	asset := schema{"type": "string", "description": "Asset ID returned by take_screenshot"}
	recordingID := schema{"type": "string", "description": "Recording ID returned by start_recording"}
	videoID := schema{"type": "string", "description": "Video ID returned by open_video, a completed recording, or an MP4 export"}
	pos := schema{"type": "number", "minimum": 0, "maximum": 1}
	point := object(schema{"x": pos, "y": pos}, "x", "y")
	box := object(schema{"x": pos, "y": pos, "width": pos, "height": pos}, "x", "y", "width", "height")
	color := schema{"type": "string", "pattern": "^#[0-9a-fA-F]{6}$"}
	lineWidth := schema{"type": "number", "minimum": 1, "maximum": 64}
	filled := schema{"type": "boolean"}
	fontSize := schema{"type": "number", "minimum": 8, "maximum": 112}
	textWidth := schema{"type": "number", "exclusiveMinimum": 0, "maximum": 1}
	boxMark := func(kind string, extra schema) schema {
		properties := schema{"type": schema{"const": kind}, "box": box, "color": color, "line_width": lineWidth}
		for key, value := range extra {
			properties[key] = value
		}
		return object(properties, "type", "box")
	}
	marks := schema{"oneOf": []schema{
		boxMark("rectangle", schema{"filled": filled}), boxMark("ellipse", schema{"filled": filled}),
		boxMark("cover", schema{}),
		boxMark("mosaic", schema{"style": schema{"type": "string", "enum": []string{"pixelate", "blur", "hexagon"}}, "strength": schema{"type": "number", "minimum": 1, "maximum": 10}}),
		boxMark("magnifier", schema{}), boxMark("crop", schema{}),
		object(schema{"type": schema{"const": "arrow"}, "from": point, "to": point, "color": color, "line_width": lineWidth}, "type", "from", "to"),
		object(schema{"type": schema{"const": "pen"}, "points": schema{"type": "array", "minItems": 2, "maxItems": 256, "items": point}, "color": color, "line_width": lineWidth}, "type", "points"),
		object(schema{"type": schema{"const": "text"}, "at": point, "text": schema{"type": "string", "minLength": 1, "maxLength": 200}, "color": color, "line_width": lineWidth, "font_size": fontSize, "text_width": textWidth}, "type", "at", "text"),
		object(schema{"type": schema{"const": "number"}, "at": point, "number": schema{"type": "integer", "minimum": 1, "maximum": 999}, "color": color}, "type", "at"),
	}}

	add("list_capture_targets", "List visible windows and displays. Use the target ID for capture. The frontmost_app flag identifies the active app, which may have multiple windows.", object(schema{}), true)
	add("take_screenshot", "Capture one window or display selected by the user. Returns an in-memory asset ID and pixel dimensions. Capture does not return image bytes.", object(schema{"target_id": schema{"type": "string", "pattern": "^(window|display):[0-9]+$"}}, "target_id"), false)
	add("find_screenshot_text", "Search for a label using local OCR. Returns only boxes for matching lines, with exact matches preferred. Coordinates are normalized to 0–1 from the top-left of the image. Ask which one to use when there are multiple plausible matches.", object(schema{"asset_id": asset, "query": schema{"type": "string", "minLength": 1, "maxLength": 200}}, "asset_id", "query"), true)
	add("apply_annotations", "Append pen strokes, arrows, outline or filled rectangles and ellipses, text, numbered labels, pixelate/blur/hexagon mosaics, magnifiers, opaque covers, or crop the final image. Coordinates are normalized to 0–1 from the top-left of the original screenshot. Crop first when later marks should still use the original screenshot coordinates. Changes are rendered in preview and export.", object(schema{"asset_id": asset, "annotations": schema{"type": "array", "minItems": 1, "maxItems": 64, "items": marks}}, "asset_id", "annotations"), false)
	add("preview_screenshot", "Return a JPEG thumbnail of the screenshot with its annotations, when preview sharing is enabled in Sakura-Cap. The MCP client may pass the image to its model.", object(schema{"asset_id": asset}, "asset_id"), true)
	add("export_screenshot", "Save the screenshot and its annotations as a new PNG in Sakura-Cap’s configured output folder. Returns the full path. Filename is optional and must be a basename.", object(schema{"asset_id": asset, "filename": schema{"type": "string", "minLength": 1, "maxLength": 180}}, "asset_id"), false)
	region := object(schema{"display_id": schema{"type": "integer", "minimum": 1}, "x": schema{"type": "number", "minimum": 0}, "y": schema{"type": "number", "minimum": 0}, "width": schema{"type": "number", "exclusiveMinimum": 0}, "height": schema{"type": "number", "exclusiveMinimum": 0}}, "display_id", "x", "y", "width", "height")
	add("start_recording", "Record a listed window or display, all displays, or a bounded region. Omit duration_seconds for manual stop; otherwise 1–14400 seconds. System audio and microphone default off. For region targets, region.display_id must match the target suffix; coordinates are display-local points from the upper left. Capture options apply only to this request. Camera/microphone require user-approved macOS permissions.", object(schema{
		"target_id": schema{"type": "string", "pattern": "^(window:[0-9]+|display:[0-9]+|display:all|region:[0-9]+)$"},
		"region":    region, "duration_seconds": schema{"type": "number", "minimum": 1, "maximum": 14400},
		"system_audio": schema{"type": "boolean"}, "microphone": schema{"type": "boolean"},
		"microphone_device_id": schema{"type": "string", "maxLength": 200},
		"codec":                schema{"type": "string", "enum": []string{"h264", "hevc"}},
		"quality":              schema{"type": "string", "enum": []string{"high", "medium", "low", "custom"}},
		"custom_bitrate_mbps":  schema{"type": "number", "minimum": 2, "maximum": 80},
		"fps":                  schema{"type": "integer", "enum": []int{30, 60}},
		"resolution":           schema{"type": "string", "enum": []string{"native", "p1080", "p720"}},
		"color_space":          schema{"type": "string", "enum": []string{"sRGB", "displayP3"}},
		"show_cursor":          schema{"type": "boolean"}, "countdown": schema{"type": "boolean"},
		"click_indicators": schema{"type": "boolean"}, "key_display": schema{"type": "boolean"},
		"camera_pip": schema{"type": "boolean"}, "camera_device_id": schema{"type": "string", "maxLength": 200},
		"camera_size":   schema{"type": "number", "minimum": 8, "maximum": 40},
		"camera_corner": schema{"type": "string", "enum": []string{"topLeft", "topRight", "bottomLeft", "bottomRight"}},
		"camera_mirror": schema{"type": "boolean"}, "show_fps_overlay": schema{"type": "boolean"},
		"sound_cues": schema{"type": "boolean"}, "all_displays": schema{"type": "boolean"},
	}, "target_id"), false)
	add("recording_status", "Poll recording lifecycle and elapsed active time. Includes paused state and each finalized video ID/path (multi-display may produce multiple files).", object(schema{"recording_id": recordingID}, "recording_id"), true)
	add("pause_recording", "Pause an active MCP recording. Paused time does not count toward the optional duration limit.", object(schema{"recording_id": recordingID}, "recording_id"), false)
	add("resume_recording", "Resume a paused MCP recording.", object(schema{"recording_id": recordingID}, "recording_id"), false)
	add("stop_recording", "Stop a recording and wait until all MP4 files are finalized. Original recordings are kept.", object(schema{"recording_id": recordingID}, "recording_id"), false)
	add("trim_video", "Backward-compatible single-range non-destructive MP4 export. For full Workbench edits use render_video.", object(schema{"video_id": videoID, "source_start": schema{"type": "number", "minimum": 0}, "source_end": schema{"type": "number", "exclusiveMinimum": 0}, "filename": schema{"type": "string", "minLength": 1, "maxLength": 180}}, "video_id", "source_start", "source_end"), false)
	add("open_video", "Open a basename-only MP4/MOV/M4V inside Sakura-Cap’s configured output folder as an MCP video asset. Arbitrary paths are never accepted.", object(schema{"filename": schema{"type": "string", "minLength": 5, "maxLength": 180}}, "filename"), false)
	add("inspect_video", "Inspect duration, dimensions, and track counts of a managed video asset.", object(schema{"video_id": videoID}, "video_id"), true)
	add("transcribe_video", "Transcribe a registered video's audio on this Mac and return subtitle cues in source seconds. Requires macOS 26 or later and an installed on-device speech model for the requested language. Audio stays on this Mac.", object(schema{"video_id": videoID, "locale": schema{"type": "string", "minLength": 2, "maxLength": 64, "description": "Speech language tag, for example zh-Hans, en-US or ja-JP. Defaults to the system locale."}}, "video_id"), true)
	segment := object(schema{"video_id": videoID, "start": schema{"type": "number", "minimum": 0}, "end": schema{"type": "number", "exclusiveMinimum": 0}}, "video_id")
	add("join_videos", "Join ranges from registered videos in order into a new MP4. Omit start or end to use the asset boundary. Each segment is fitted to the first video's oriented canvas. Returns a video ID for further editing.", object(schema{"segments": schema{"type": "array", "minItems": 2, "maxItems": 32, "items": segment}, "filename": schema{"type": "string", "minLength": 1, "maxLength": 180}}, "segments"), false)
	edit := object(schema{
		"format":      schema{"type": "string", "enum": []string{"mp4", "gif", "frame", "srt"}},
		"clips":       schema{"type": "array", "maxItems": 500, "items": object(schema{"start": schema{"type": "number", "minimum": 0}, "end": schema{"type": "number", "exclusiveMinimum": 0}, "gain": schema{"type": "number", "minimum": 0, "maximum": 2}, "muted": schema{"type": "boolean"}, "fadeIn": schema{"type": "number", "minimum": 0}, "fadeOut": schema{"type": "number", "minimum": 0}}, "start", "end")},
		"lanes":       schema{"type": "array", "maxItems": 32, "items": object(schema{"trackIndex": schema{"type": "integer", "minimum": 0}, "gain": schema{"type": "number", "minimum": 0, "maximum": 2}, "muted": schema{"type": "boolean"}}, "trackIndex")},
		"gains":       schema{"type": "array", "maxItems": 2048, "items": object(schema{"trackIndex": schema{"type": "integer", "minimum": 0}, "start": schema{"type": "number", "minimum": 0}, "end": schema{"type": "number", "exclusiveMinimum": 0}, "gain": schema{"type": "number", "minimum": 0, "maximum": 2}}, "trackIndex", "start", "end", "gain")},
		"focus":       schema{"type": "array", "maxItems": 256, "items": object(schema{"start": schema{"type": "number", "minimum": 0}, "end": schema{"type": "number", "exclusiveMinimum": 0}, "box": box, "zoom": schema{"type": "number", "minimum": 1, "maximum": 8}}, "start", "end", "box")},
		"annotations": schema{"type": "array", "maxItems": 64, "items": object(schema{"start": schema{"type": "number", "minimum": 0}, "end": schema{"type": "number", "exclusiveMinimum": 0}, "mark": marks}, "start", "end", "mark")},
		"watermark":   object(schema{"text": schema{"type": "string", "maxLength": 200}, "position": schema{"type": "string", "enum": []string{"topLeft", "topCenter", "topRight", "centerLeft", "center", "centerRight", "bottomLeft", "bottomCenter", "bottomRight"}}, "opacity": schema{"type": "number", "minimum": 0, "maximum": 1}}, "text"),
		"subtitles":   schema{"type": "array", "maxItems": 10000, "items": object(schema{"start": schema{"type": "number", "minimum": 0}, "end": schema{"type": "number", "exclusiveMinimum": 0}, "text": schema{"type": "string", "maxLength": 500}}, "start", "end", "text")},
		"voiceover":   schema{"type": "array", "maxItems": 64, "description": "Non-overlapping on-device system voice cues in edited timeline seconds. MP4 only.", "items": object(schema{"start": schema{"type": "number", "minimum": 0}, "end": schema{"type": "number", "exclusiveMinimum": 0}, "text": schema{"type": "string", "minLength": 1, "maxLength": 500}, "voiceID": schema{"type": "string", "maxLength": 200}, "rate": schema{"type": "number", "minimum": 0.6, "maximum": 1.8}}, "start", "end", "text")},
		"frameTime":   schema{"type": "number", "minimum": 0}, "gifFPS": schema{"type": "integer", "minimum": 1, "maximum": 24}, "maxDimension": schema{"type": "integer", "minimum": 64, "maximum": 1920},
	}, "format")
	add("render_video", "Render a declarative, non-destructive Workbench edit: ordered multi-clip trim/split/reorder/delete, per-clip and per-lane audio gain/mute/fades, local gain ranges, focus zoom, timed annotations and mosaic, watermark, subtitles, and MP4/GIF/PNG-frame/SRT export. Clip/focus/annotation/gain times use source seconds; subtitle and frame times use edited timeline seconds. Source is never modified/deleted.", object(schema{"video_id": videoID, "edit": edit, "filename": schema{"type": "string", "minLength": 1, "maxLength": 180}}, "video_id", "edit"), false)
	return server
}

type bridgeReply struct {
	Result map[string]json.RawMessage `json:"result"`
	Error  *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

func call(ctx context.Context, socket, method string, arguments json.RawMessage) *mcp.CallToolResult {
	fail := func(code, message string) *mcp.CallToolResult {
		return &mcp.CallToolResult{IsError: true, Content: []mcp.Content{&mcp.TextContent{Text: code + ": " + message}}}
	}
	params := map[string]json.RawMessage{}
	if len(arguments) > 0 {
		if err := json.Unmarshal(arguments, &params); err != nil || params == nil {
			return fail("invalid_arguments", "Provide an object of tool arguments.")
		}
	}
	params["method"], _ = json.Marshal(method)
	request, err := json.Marshal(params)
	if err != nil || len(request) > 32*1024 {
		return fail("invalid_arguments", "Tool arguments exceed the request limit.")
	}

	unavailable := func() *mcp.CallToolResult {
		return fail("app_unavailable", "Open Sakura-Cap and enable External MCP Tools in Settings → General (macOS 14 or later).")
	}
	info, err := os.Lstat(filepath.Dir(socket))
	if err != nil || !info.IsDir() || info.Mode().Perm() != 0700 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		return unavailable()
	}
	dialer := net.Dialer{Timeout: 2 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", socket)
	if err != nil {
		return unavailable()
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	deadline := 90 * time.Second
	switch method {
	case "stop_recording", "trim_video", "render_video", "join_videos", "transcribe_video":
		deadline = 10 * time.Minute
	}
	_ = conn.SetDeadline(time.Now().Add(deadline))
	if _, err := conn.Write(append(request, '\n')); err != nil {
		return fail("bridge_error", "Could not send the request to Sakura-Cap.")
	}
	response, err := bufio.NewReaderSize(conn, 2*1024*1024).ReadSlice('\n')
	if err != nil {
		return fail("bridge_error", "Sakura-Cap did not return a complete response.")
	}
	var reply bridgeReply
	if err := json.Unmarshal(response, &reply); err != nil {
		return fail("bridge_error", "Sakura-Cap returned an invalid response.")
	}
	if reply.Error != nil {
		return fail(reply.Error.Code, reply.Error.Message)
	}
	if reply.Result == nil {
		return fail("bridge_error", "Sakura-Cap returned no result.")
	}

	var content []mcp.Content
	if encoded, ok := reply.Result["image_base64"]; ok {
		var image []byte
		if method != "preview_screenshot" || json.Unmarshal(encoded, &image) != nil || len(image) == 0 {
			return fail("bridge_error", "Sakura-Cap returned an invalid preview.")
		}
		delete(reply.Result, "image_base64")
		content = append(content, &mcp.ImageContent{Data: image, MIMEType: "image/jpeg"})
	}
	text, err := json.Marshal(reply.Result)
	if err != nil {
		return fail("bridge_error", "Could not encode the result.")
	}
	content = append(content, &mcp.TextContent{Text: string(text)})
	return &mcp.CallToolResult{Content: content, StructuredContent: reply.Result}
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("sakura-cap-mcp 0.1.0")
		return
	}
	socket := fmt.Sprintf("/tmp/sakuracap-mcp-%d/screen.sock", os.Geteuid())
	if err := newServer(socket).Run(context.Background(), &mcp.StdioTransport{}); err != nil {
		fmt.Fprintln(os.Stderr, "sakura-cap-mcp:", err)
		os.Exit(1)
	}
}
