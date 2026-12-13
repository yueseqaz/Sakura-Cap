import AppKit
import SwiftUI

/// 3-2-1 倒计时覆盖层。倒计时期间 writer 未 arm，画面不落盘 → 倒计时不会出现在视频中。
@MainActor
enum CountdownCoordinator {
    static func run(seconds: Int, on screens: [NSScreen], shouldContinue: @escaping () -> Bool) async {
        guard !screens.isEmpty, seconds > 0 else { return }
        let model = CountdownModel(initialValue: seconds)
        var windows: [NSWindow] = []
        for screen in screens {
            let window = CountdownWindow(screen: screen)
            window.contentView = NSHostingView(
                rootView: CountdownView(model: model)
                    .frame(width: screen.frame.width, height: screen.frame.height)
            )
            Motion.fadeInWindow(window, finalOrigin: screen.frame.origin, duration: Motion.fast)
            windows.append(window)
        }
        var remaining = seconds
        while remaining > 0 {
            guard shouldContinue() else { break }
            withAnimation(Motion.reduceMotion ? .easeOut(duration: 0.1) : .spring(response: 0.28, dampingFraction: 0.82)) {
                model.value = remaining
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            remaining -= 1
        }
        // 必须等淡出真正结束再返回：调用方紧接着 arm writer，倒计时覆盖层
        // （全屏 15% 黑 + 数字）若还在屏上，会作为「开头一帧黑」写进视频。
        if !windows.isEmpty {
            await withCheckedContinuation { continuation in
                let group = DispatchGroup()
                for window in windows {
                    group.enter()
                    Motion.fadeOutWindow(window, duration: Motion.fast) { group.leave() }
                }
                group.notify(queue: .main) { continuation.resume() }
            }
        }
    }
}

@MainActor
final class CountdownModel: ObservableObject {
    @Published var value: Int

    init(initialValue: Int = 3) {
        self.value = initialValue
    }
}

final class CountdownWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        // 置于 RecordingHUD (.screenSaver) 之下，让取消按钮始终清晰可点
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // The writer is armed only after the countdown is dismissed.
        sharingType = .readOnly
        hasShadow = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct CountdownView: View {
    @ObservedObject var model: CountdownModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.opacity(0.15)
            Text("\(max(model.value, 1))")
                .font(.system(size: 170, weight: .bold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 24)
                .id(model.value)
                .transition(reduceMotion
                    ? .opacity
                    : .asymmetric(
                        insertion: .scale(scale: 1.2).combined(with: .opacity),
                        removal: .scale(scale: 0.85).combined(with: .opacity)
                    ))
        }
    }
}
