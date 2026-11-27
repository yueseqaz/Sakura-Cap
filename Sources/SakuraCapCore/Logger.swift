import Foundation
import os

// 统一日志。查看：log stream --predicate 'process == "SakuraCap"' --level debug
public enum Log {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.sakura.sakuracap"
    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let capture = Logger(subsystem: subsystem, category: "capture")
    public static let writer = Logger(subsystem: subsystem, category: "writer")
    public static let audio = Logger(subsystem: subsystem, category: "audio")
    public static let indicator = Logger(subsystem: subsystem, category: "indicator")
    public static let permission = Logger(subsystem: subsystem, category: "permission")
}
