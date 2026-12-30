import Foundation

public struct CachedDDIPaths: Equatable, Sendable {
    public let imagePath: String
    public let trustCachePath: String
    public let manifestPath: String

    public init(imagePath: String, trustCachePath: String, manifestPath: String) {
        self.imagePath = imagePath
        self.trustCachePath = trustCachePath
        self.manifestPath = manifestPath
    }
}

public enum DeveloperDiskImageError: LocalizedError, Sendable {
    case directoryUnavailable
    case downloadFailed(String)
    case invalidFile(String)

    public var errorDescription: String? {
        switch self {
        case .directoryUnavailable:
            return L10n.tr("ddi.error.dir_unavailable")
        case .downloadFailed(let detail):
            return L10n.format("ddi.error.download_failed", detail)
        case .invalidFile(let detail):
            return L10n.format("ddi.error.invalid_file", detail)
        }
    }
}

/// Manages local caching, automatic multi-mirror downloading, and manual offline importing
/// of Apple's Personalized Developer Disk Image (`Image.dmg`, `Image.dmg.trustcache`, `BuildManifest.plist`)
/// required when mounting `/System/Developer` (`dtservicehub`) on iOS 17–27.4+ after a device reboot.
public final class DeveloperDiskImageManager: @unchecked Sendable {
    public static let shared = DeveloperDiskImageManager()

    public static let defaultBaseURLs: [String] = [
        "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized",
        "https://ghfast.top/https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized",
        "https://mirror.ghproxy.com/https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized",
    ]

    private let lock = NSLock()

    private init() {}

    public func cacheDirectory() throws -> URL {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw DeveloperDiskImageError.directoryUnavailable
        }
        let dir = appSupport
            .appendingPathComponent("Reloc", isDirectory: true)
            .appendingPathComponent("PersonalizedDDI", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDir = dir
        try? mutableDir.setResourceValues(values)
        return dir
    }

    private func fileSize(at url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// Returns cached Personalized DDI file paths if all 3 required files are present and valid.
    public func cachedPaths() -> CachedDDIPaths? {
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try? cacheDirectory() else { return nil }
        let img = dir.appendingPathComponent("Image.dmg")
        let tc = dir.appendingPathComponent("Image.dmg.trustcache")
        let man = dir.appendingPathComponent("BuildManifest.plist")
        guard fileSize(at: img) >= 1_000_000,
              fileSize(at: tc) >= 128,
              fileSize(at: man) >= 10_000 else {
            return nil
        }
        return CachedDDIPaths(
            imagePath: img.path,
            trustCachePath: tc.path,
            manifestPath: man.path
        )
    }

    public var isCached: Bool {
        cachedPaths() != nil
    }

    public func missingFileNames() -> [String] {
        guard let dir = try? cacheDirectory() else {
            return ["BuildManifest.plist", "Image.dmg.trustcache", "Image.dmg"]
        }
        var missing: [String] = []
        if fileSize(at: dir.appendingPathComponent("BuildManifest.plist")) < 10_000 {
            missing.append("BuildManifest.plist")
        }
        if fileSize(at: dir.appendingPathComponent("Image.dmg.trustcache")) < 128 {
            missing.append("Image.dmg.trustcache")
        }
        if fileSize(at: dir.appendingPathComponent("Image.dmg")) < 1_000_000 {
            missing.append("Image.dmg")
        }
        return missing
    }

    public func clearCache() {
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try? cacheDirectory() else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Imports one of the 3 DDI files (`Image.dmg`, `Image.dmg.trustcache`, or `BuildManifest.plist`) manually.
    @discardableResult
    public func importComponentFile(from sourceURL: URL) throws -> String {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: sourceURL)
        let lowerName = sourceURL.lastPathComponent.lowercased()

        let targetName: String
        if lowerName.hasSuffix(".trustcache") || lowerName.contains("trustcache") {
            guard data.count >= 128 && data.count <= 2_000_000 else {
                throw DeveloperDiskImageError.invalidFile("Image.dmg.trustcache")
            }
            targetName = "Image.dmg.trustcache"
        } else if lowerName.hasSuffix(".plist") || lowerName.contains("buildmanifest") {
            guard data.count >= 10_000,
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  dict["BuildIdentities"] != nil else {
                throw DeveloperDiskImageError.invalidFile("BuildManifest.plist")
            }
            targetName = "BuildManifest.plist"
        } else if lowerName.hasSuffix(".dmg") {
            guard data.count >= 1_000_000 else {
                throw DeveloperDiskImageError.invalidFile("Image.dmg")
            }
            targetName = "Image.dmg"
        } else if let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  dict["BuildIdentities"] != nil {
            targetName = "BuildManifest.plist"
        } else {
            throw DeveloperDiskImageError.invalidFile(sourceURL.lastPathComponent)
        }

        lock.lock()
        defer { lock.unlock() }
        let dir = try cacheDirectory()
        let dest = dir.appendingPathComponent(targetName)
        try data.write(to: dest, options: .atomic)
        return targetName
    }

    /// Ensures all 3 Personalized DDI files are cached locally, downloading any missing files
    /// from configured / fallback mirrors.
    public func ensureDownloaded(
        customBaseURL: String? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> CachedDDIPaths {
        if let existing = cachedPaths() {
            return existing
        }

        let dir = try cacheDirectory()
        var bases: [String] = []
        if let custom = customBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            let clean = custom.hasSuffix("/") ? String(custom.dropLast()) : custom
            bases.append(clean)
        }
        for b in Self.defaultBaseURLs where !bases.contains(b) {
            bases.append(b)
        }

        let specs: [(name: String, minBytes: Int, isPlist: Bool, timeout: TimeInterval)] = [
            ("BuildManifest.plist", 10_000, true, 20.0),
            ("Image.dmg.trustcache", 128, false, 15.0),
            ("Image.dmg", 1_000_000, false, 90.0),
        ]

        for spec in specs {
            let dest = dir.appendingPathComponent(spec.name)
            if fileSize(at: dest) >= spec.minBytes {
                continue
            }
            onStatus?(L10n.format("ddi.status.downloading_file", spec.name))
            var lastError = "Unknown network error"
            var downloadedData: Data?

            for base in bases {
                guard let url = URL(string: "\(base)/\(spec.name)") else { continue }
                var req = URLRequest(url: url)
                req.timeoutInterval = spec.timeout
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.setValue("Reloc/1.1 (iOS)", forHTTPHeaderField: "User-Agent")

                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                        lastError = "HTTP \(code)"
                        continue
                    }
                    guard data.count >= spec.minBytes else {
                        lastError = "Incomplete response (\(data.count) bytes)"
                        continue
                    }
                    if spec.isPlist {
                        guard let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                              dict["BuildIdentities"] != nil else {
                            lastError = "Invalid BuildManifest.plist payload"
                            continue
                        }
                    }
                    downloadedData = data
                    break
                } catch {
                    lastError = error.localizedDescription
                }
            }

            guard let validData = downloadedData else {
                throw DeveloperDiskImageError.downloadFailed("\(spec.name): \(lastError)")
            }

            lock.lock()
            do {
                try validData.write(to: dest, options: .atomic)
                lock.unlock()
            } catch {
                lock.unlock()
                throw DeveloperDiskImageError.downloadFailed("\(spec.name): \(error.localizedDescription)")
            }
        }

        guard let ready = cachedPaths() else {
            throw DeveloperDiskImageError.downloadFailed("DDI verification failed after download")
        }
        return ready
    }
}
