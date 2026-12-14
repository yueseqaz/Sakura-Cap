# Sakura-Cap MCP

支持 MCP 本地 `stdio` 服务的外部客户端可以截屏、标注，也可以控制屏幕录制并调用视频工作台进行多段剪辑、画面效果和多格式导出。需要 macOS 14 或更新版本。

MCP 服务随应用一起分发，位于 `Sakura-Cap.app/Contents/MacOS/sakura-cap-mcp`，不需要单独编译。客户端统一通过应用主程序启动：

```
命令：/Applications/Sakura-Cap.app/Contents/MacOS/SakuraCap
参数：--mcp
```

## 安装

1. 打开 Sakura-Cap，在「设置 → 通用 → 外部截图工具」开启「启用外部 MCP 工具」并选择输出目录；如需让模型看到截图缩略图，再开启「允许返回截图预览」。
2. 在同一区域选好客户端（Claude Code / Claude Desktop / Cursor），点「复制配置」。
3. 粘贴到对应客户端并重启它：
   - Claude Code：把命令粘贴到终端执行一次
   - Claude Desktop：合并进 `~/Library/Application Support/Claude/claude_desktop_config.json`
   - Cursor：合并进 `~/.cursor/mcp.json`
4. 保持 Sakura-Cap 运行，并在 macOS「隐私与安全性 → 屏幕与系统音频录制」中允许 Sakura-Cap。

试一句「截取我选的窗口，把『保存』框出来，导出 PNG」。

截图资产按 8 张 / 4000 万像素封顶，超过 5 分钟没有新调用会整体释放；关闭「启用外部 MCP 工具」也会立即释放。

## 工具

| 工具 | 用法 |
| --- | --- |
| `list_capture_targets` | 列出可见窗口和显示器，供用户确认目标。 |
| `take_screenshot` | 传入 `target_id`，获得 `asset_id` 和原始像素尺寸。 |
| `find_screenshot_text` | 传入 `asset_id` 和 `query`，使用本机 OCR 返回匹配文字行的位置。优先返回整行匹配，其次返回包含匹配。有多个候选时请让用户确认。 |
| `apply_annotations` | 传入 `asset_id` 和 `annotations`，追加画笔、箭头、矩形、椭圆、文字、序号、马赛克、放大镜或裁剪。标注坐标归一化到 0–1，使用截图左上角为原点。 |
| `preview_screenshot` | 传入 `asset_id`，获取带标注的 JPEG 缩略图，最长边 960 像素。需要单独开启「允许返回截图预览」。 |
| `export_screenshot` | 传入 `asset_id` 和可选的文件名 `filename`，在设置中的输出目录保存一份完整分辨率 PNG。重名时自动编号。 |
| `start_recording` | 目标可以是列表中的 `window:<id>` / `display:<id>`、`display:all`，或显式给出坐标的 `region:<display_id>`。不传 `duration_seconds` 时持续录制直到手动停止；传入时长限 1–14400 秒。系统声音、麦克风默认关闭。可设置麦克风设备、相机画中画、点击/键盘提示、倒计时、编码器、画质、码率、帧率、分辨率、色彩空间及光标。返回 `recording_id`。 |
| `recording_status` | 返回状态、活动录制秒数、暂停状态；多屏时完成后返回所有 `video_ids` 和路径。 |
| `pause_recording` / `resume_recording` | 暂停或继续指定录制；暂停时长不计入录制时限。 |
| `stop_recording` | 停止并等待所有 MP4 完成写入。多显示器并行录制可能生成多个素材。 |
| `open_video` / `inspect_video` | 从设置的输出目录按文件 basename 注册视频素材并查看时长、尺寸和音轨数；不接受任意路径。 |
| `trim_video` | 兼容的单区间剪辑接口。新需求优先用 `render_video`。 |
| `join_videos` | 按顺序拼接 2–32 个已注册的视频区间，生成新的 MP4 和 `video_id`。 |
| `transcribe_video` | 在本机将视频音轨转成带源时间的字幕条。需要 macOS 26 或更新版本和已安装的对应语言模型。 |
| `render_video` | 传入 `video_id` 与 `edit` 文档，可多段裁剪、分割/重排/删除（有序源区间）、片段静音/音量/淡入淡出、音轨音量/静音、局部音量段、画面聚焦、定时标注/马赛克、水印、字幕，并导出 MP4、GIF、PNG 帧或 SRT。 |

### 完整录制

典型流程：列出目标 → `start_recording` → 轮询状态，并可暂停/继续 → `stop_recording`（或设定时长自动停止）→ 获取视频素材 ID。显示器 ID 必须来自当前目标列表；`region` 使用显示器逻辑点坐标、左上角为原点，且矩形至少 24×24 pt 并完整位于该显示器内。多显示器模式写出多个文件，录音轨只附在主显示器视频上。

将 `system_audio`、`microphone` 或 `camera_pip` 设为 `true` 可分别启用对应输入。麦克风和相机受 macOS 权限及设备可用性影响。录制配置仅对当次请求生效。时长限制按实际采集时间计算。输出写入 Sakura-Cap 设置的目录。关闭 MCP 会取消尚未开始的录制，已开始的录制可通过 App 录制控制条停止，也会遵循已设置的自动停止时限。

### 视频工作台编辑

`open_video` 的 `filename` 必须是在配置输出目录中的文件 basename，例如 `capture.mp4`，不能给路径。`render_video.edit` 字段、范围和输出：

- `format`: `mp4` / `gif` / `frame` / `srt`。帧格式返回 PNG；GIF 可以设置 `gifFPS` (1–24) 与 `maxDimension` (64–1920)。
- `clips`: `[{"start":0,"end":5,"gain":1,"muted":false,"fadeIn":0,"fadeOut":0}]`，按**源视频秒数**描述有序磁性时间线。调整范围即裁剪，多个范围可切除中段，调换数组顺序即重排，重复范围也可用于拆分，省略区间相当于删除。默认整段。
- `lanes`: 按 `inspect_video` 的音轨索引设置 `gain` (0–2) 和 `muted`。
- `gains`: `[{"trackIndex":0,"start":1,"end":3,"gain":0}]`，源时间上的局部音量段。
- `focus`: `[{"start":1,"end":4,"box":{"x":0.2,"y":0.2,"width":0.4,"height":0.4},"zoom":2}]`，源时间范围、归一化左上角画面坐标、1–8× 缩放。
- `annotations`: `[{"start":1,"end":3,"mark":{"type":"arrow","from":{"x":0.1,"y":0.2},"to":{"x":0.7,"y":0.8}}}]`。使用截图标注的 mark 格式；视频支持画笔、箭头、矩形/椭圆、文字、序号和马赛克，不支持截图专用的裁剪/放大镜。
- `watermark`: 全局文字水印，例如 `{"text":"内部预览","position":"bottomRight","opacity":0.7}`。
- `subtitles` 使用编辑后时间轴上的字幕条，例如 `[{"start":0,"end":2,"text":"字幕"}]`。可在 MP4、GIF 和 PNG 帧中烧录字幕，也可单独导出 SRT。
- `voiceover` 使用编辑后的时间轴。MP4 可加入最多 64 条互不重叠的配音，例如 `[{"start":0,"end":2,"text":"欢迎观看"}]`。可选 `voiceID` 指定已安装的系统音色，`rate` 调整语速（0.6–1.8 倍）。配音在本机生成，超出指定区间的部分会裁掉。
- `frameTime` 使用编辑后时间轴上的秒数选择 PNG 帧。

跨素材编辑时，先向 `join_videos` 传入有序的 `segments` 数组，每段包含 `video_id` 和可选的源时间 `start`、`end`。拼接以第一段视频的画布为准，其他画面按比例适配。返回的 `video_id` 可直接传给 `render_video` 继续添加效果。

`transcribe_video` 接收 `video_id` 和可选的 `locale`（如 `zh-Hans` 或 `en-US`），返回源时间的 `cues`。整段导出时可直接用作 `subtitles`，剪辑后须映射到编辑后的时间轴。工具只使用已安装的本机语音识别模型。音频留在本机，转写文字会返回给调用工具。

每个编辑输出都是新文件。临时渲染写入受限目录，成功后移入设置目录。关闭 MCP 或重启 App 后，可用 `open_video` 重新注册视频。单条 MCP 请求的 JSON 上限为 32 KiB，剪辑、拼接和转写请求的连接时限为 10 分钟。

标注坐标以原图左上角为 `(0, 0)`，右下角为 `(1, 1)`。`find_screenshot_text` 返回的 `matches` 中每个对象都可以直接作为一个矩形的 `box`。

全部标注类型和参数：

- `pen`：`points` 为 2–256 个归一化坐标，可选 `line_width`、`color`。
- `arrow`：`from` 和 `to` 两端点，可选 `line_width`、`color`。
- `rectangle` / `ellipse`：`box`，可选 `filled`、`line_width`、`color`。
- `text`：`at`、`text`，可选 `font_size`、`text_width`（文字框最大宽度，占原图宽度比例 0–1）、`color`。设置 `text_width` 可让长文字自动换行并避免跑出画布。
- `number`：`at`，可选 `number`（默认从 1 递增）、`color`。
- `mosaic`：`box`，可选 `style`（`pixelate` / `blur` / `hexagon`）、`strength`（1–10）、`color`。
- `magnifier`：`box`，可选 `line_width`、`color`。
- `cover`：`box`，默认纯黑遮挡，可用 `color` 指定颜色。
- `crop`：`box`；将图片裁到这个区域，只保留区域内的最终画面。裁剪框坐标仍按**原始截图**计算；之后添加的标注也仍使用原始截图坐标。

线宽单位为输出图像像素，默认按图像宽度自适应。所有填框和点坐标都必须在截图边界内。

```json
{
  "asset_id": "<take_screenshot 返回的 ID>",
  "annotations": [
    {"type": "rectangle", "box": {"x": 0.70, "y": 0.10, "width": 0.18, "height": 0.09}},
    {"type": "arrow", "from": {"x": 0.53, "y": 0.28}, "to": {"x": 0.70, "y": 0.18}},
    {"type": "text", "at": {"x": 0.45, "y": 0.31}, "text": "保存"},
    {"type": "pen", "points": [{"x": 0.10, "y": 0.50}, {"x": 0.20, "y": 0.46}, {"x": 0.27, "y": 0.53}]},
    {"type": "ellipse", "box": {"x": 0.30, "y": 0.50, "width": 0.15, "height": 0.12}},
    {"type": "number", "at": {"x": 0.52, "y": 0.50}, "number": 1},
    {"type": "mosaic", "box": {"x": 0.10, "y": 0.75, "width": 0.15, "height": 0.10}, "style": "blur"},
    {"type": "magnifier", "box": {"x": 0.30, "y": 0.70, "width": 0.15, "height": 0.15}},
    {"type": "cover", "box": {"x": 0.50, "y": 0.75, "width": 0.10, "height": 0.10}, "color": "#000000"},
    {"type": "crop", "box": {"x": 0.05, "y": 0.05, "width": 0.90, "height": 0.90}}
  ]
}
```

截图素材保存在应用内存中，最多保留最近 8 份，总计 4000 万像素。App 退出或关闭截图 MCP 后，已保存的 PNG 仍可在输出目录查看。

外部 MCP 默认关闭。开启后，同一用户下的本地进程可经由套接字列出可见窗口并调用截图、录屏及视频剪辑工具。「允许返回截图预览」默认关闭。开启后，外部客户端可能把截图缩略图发送给它使用的模型。录制和导出的文件保存在应用设置的目录中，可通过 `open_video` 重新注册已有的 MP4、MOV 或 M4V 文件。
