// [INPUT]: 依赖 ImageHost、AppSettings 与 Foundation 环境变量。
// [OUTPUT]: 提供 --image-host-probe 命令行探针，读取环境变量配置并执行一次上传。
// [POS]: 图床上传的离线回归入口，配合本地 mock HTTP 服务验证请求与签名。
import Foundation

enum ImageHostProbe {
    static func runIfRequested() -> Bool {
        guard CommandLine.arguments.contains("--image-host-probe") else { return false }
        setvbuf(stdout, nil, _IONBF, 0)
        let suite = "com.sakuracap.imagehostprobe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let settings = AppSettings(defaults: defaults)
        let env = ProcessInfo.processInfo.environment
        let provider = env["IH_PROVIDER"] ?? "minio"
        settings.imageHostPathPattern = env["IH_PATH"] ?? "sakura-cap/{date}/{time}-{rand}"
        switch provider {
        case "minio":
            settings.imageHostProvider = .minio
            settings.imageHostMinioEndpoint = env["IH_ENDPOINT"] ?? ""
            settings.imageHostMinioRegion = env["IH_REGION"] ?? "us-east-1"
            settings.imageHostMinioBucket = env["IH_BUCKET"] ?? ""
            settings.imageHostMinioAccessKeyID = env["IH_ACCESS_KEY"] ?? ""
            settings.imageHostMinioSecretKey = env["IH_SECRET_KEY"] ?? ""
            settings.imageHostMinioPublicPrefix = env["IH_PUBLIC_PREFIX"] ?? ""
        case "oss":
            settings.imageHostProvider = .oss
            settings.imageHostOSSEndpoint = env["IH_ENDPOINT"] ?? ""
            settings.imageHostOSSBucket = env["IH_BUCKET"] ?? ""
            settings.imageHostOSSAccessKeyID = env["IH_ACCESS_KEY"] ?? ""
            settings.imageHostOSSSecretKey = env["IH_SECRET_KEY"] ?? ""
            settings.imageHostOSSSecurityToken = env["IH_TOKEN"] ?? ""
            settings.imageHostOSSPublicPrefix = env["IH_PUBLIC_PREFIX"] ?? ""
        case "s3":
            settings.imageHostProvider = .s3
            settings.imageHostS3Endpoint = env["IH_ENDPOINT"] ?? ""
            settings.imageHostS3Region = env["IH_REGION"] ?? "auto"
            settings.imageHostS3Bucket = env["IH_BUCKET"] ?? ""
            settings.imageHostS3AccessKeyID = env["IH_ACCESS_KEY"] ?? ""
            settings.imageHostS3SecretKey = env["IH_SECRET_KEY"] ?? ""
            settings.imageHostS3PublicPrefix = env["IH_PUBLIC_PREFIX"] ?? ""
        default:
            print("PROBE IMAGEHOST ERROR unknown provider \(provider)")
            exit(2)
        }
        // 1x1 透明 PNG
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2nYQAAAAASUVORK5CYII=") ?? Data([0x89, 0x50, 0x4E, 0x47])
        Task {
            do {
                let url = try await ImageHost.upload(png: png, settings: settings)
                defaults.removePersistentDomain(forName: suite)
                print("PROBE IMAGEHOST OK \(url)")
                exit(0)
            } catch {
                defaults.removePersistentDomain(forName: suite)
                print("PROBE IMAGEHOST ERROR \(error.localizedDescription)")
                exit(1)
            }
        }
        dispatchMain()
    }
}
