import AppKit
import CryptoKit
import Foundation

public struct SemVer: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init?(_ raw: String) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)
            .split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        let parts = cleaned.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return nil }
        self.major = parts[0]
        self.minor = parts[1]
        self.patch = parts.count >= 3 ? parts[2] : 0
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

public struct ReleaseInfo: Equatable, Sendable {
    public let version: String
    public let tagName: String
    public let htmlURL: URL
    public let assetName: String
    public let assetURL: URL
    public let checksumURL: URL?
    public let notes: String

    public init(
        version: String,
        tagName: String,
        htmlURL: URL,
        assetName: String,
        assetURL: URL,
        checksumURL: URL?,
        notes: String
    ) {
        self.version = version
        self.tagName = tagName
        self.htmlURL = htmlURL
        self.assetName = assetName
        self.assetURL = assetURL
        self.checksumURL = checksumURL
        self.notes = notes
    }
}

public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(current: String)
    case available(ReleaseInfo)
    case downloading(version: String)
    case installing(version: String)
    case error(String)

    public var availableRelease: ReleaseInfo? {
        if case .available(let r) = self { return r }
        return nil
    }
}

private struct GitHubReleaseDTO: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: String
    }
    let tag_name: String
    let html_url: String
    let body: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [Asset]
}

@MainActor
public final class UpdateManager: ObservableObject {
    @Published public private(set) var state: UpdateState = .idle

    public let repoSlug: String
    public let currentVersionString: String

    private var periodicTimer: Timer?
    private var dismissGeneration: Int = 0

    private func setTransientState(_ newState: UpdateState, autoClearAfter seconds: Double) {
        dismissGeneration &+= 1
        let gen = dismissGeneration
        state = newState
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, self.dismissGeneration == gen else { return }
            self.state = .idle
        }
    }

    public init(repoSlug: String? = nil, currentVersion: String? = nil) {
        let info = Bundle.main.infoDictionary
        self.repoSlug = repoSlug
            ?? (info?["RetunnelGitHubRepo"] as? String)
            ?? "chainlinn/Retunnel"
        self.currentVersionString = currentVersion
            ?? (info?["CFBundleShortVersionString"] as? String)
            ?? "0.1.0"
    }

    deinit {
        periodicTimer?.invalidate()
    }

    public func startAutoChecks() {
        guard periodicTimer == nil else { return }
        // Quiet initial check 5s after launch
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await self?.checkForUpdates(userInitiated: false)
        }
        // Periodic check every 6 hours
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkForUpdates(userInitiated: false)
            }
        }
    }

    public func checkForUpdates(userInitiated: Bool) async {
        if case .checking = state { return }
        if case .downloading = state { return }
        if case .installing = state { return }

        if userInitiated {
            state = .checking
        }

        guard let url = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest") else {
            if userInitiated { state = .error(L10n.tr("无效的仓库地址", "Invalid repository slug")) }
            return
        }

        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Retunnel/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                if userInitiated { state = .error(L10n.tr("网络响应异常", "Unexpected network response")) }
                return
            }
            if http.statusCode == 404 {
                if userInitiated { setTransientState(.upToDate(current: currentVersionString), autoClearAfter: 3.5) }
                return
            }
            guard (200...299).contains(http.statusCode) else {
                if userInitiated { setTransientState(.error(L10n.tr("GitHub API 返回 HTTP \(http.statusCode)", "GitHub API returned HTTP \(http.statusCode)")), autoClearAfter: 5.5) }
                return
            }

            let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
            guard dto.draft != true, dto.prerelease != true else {
                if userInitiated { setTransientState(.upToDate(current: currentVersionString), autoClearAfter: 3.5) }
                return
            }

            guard let latestVer = SemVer(dto.tag_name),
                  let curVer = SemVer(currentVersionString) else {
                if userInitiated { setTransientState(.error(L10n.tr("版本号格式无法解析：\(dto.tag_name)", "Unrecognized version tag: \(dto.tag_name)")), autoClearAfter: 5.5) }
                return
            }

            if latestVer <= curVer {
                if userInitiated {
                    setTransientState(.upToDate(current: currentVersionString), autoClearAfter: 3.5)
                }
                return
            }

            guard let htmlURL = URL(string: dto.html_url),
                  let asset = Self.pickAsset(from: dto.assets),
                  let assetURL = URL(string: asset.browser_download_url) else {
                if userInitiated { state = .error(L10n.tr("发现 \(dto.tag_name)，但未找到对应架构的安装包", "Found \(dto.tag_name), but no matching architecture archive")) }
                return
            }

            let checksumURL = dto.assets
                .first(where: { $0.name.lowercased().contains("sha256") })
                .flatMap { URL(string: $0.browser_download_url) }

            let info = ReleaseInfo(
                version: latestVer.description,
                tagName: dto.tag_name,
                htmlURL: htmlURL,
                assetName: asset.name,
                assetURL: assetURL,
                checksumURL: checksumURL,
                notes: (dto.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            )
            state = .available(info)
        } catch {
            if userInitiated {
                setTransientState(.error(L10n.tr("检查更新失败：\(error.localizedDescription)", "Update check failed: \(error.localizedDescription)")), autoClearAfter: 5.5)
            }
        }
    }

    public func downloadAndInstall(release: ReleaseInfo, beforeRestart: @escaping @MainActor () async -> Void) async {
        let bundleURL = Bundle.main.bundleURL
        let parentDir = bundleURL.deletingLastPathComponent()
        let canSelfReplace = bundleURL.pathExtension == "app"
            && FileManager.default.isWritableFile(atPath: parentDir.path)

        guard canSelfReplace else {
            NSWorkspace.shared.open(release.htmlURL)
            state = .error(L10n.tr("当前运行路径不可原地替换，已打开 GitHub Release 页面", "Bundle location is not writable; opened GitHub Release page"))
            return
        }

        state = .downloading(version: release.version)

        do {
            let (zipTmpURL, resp) = try await URLSession.shared.download(from: release.assetURL)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                state = .error(L10n.tr("下载更新包失败", "Failed to download update archive"))
                return
            }

            let stageDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("retunnel-update-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
            let stagedZip = stageDir.appendingPathComponent(release.assetName)
            try FileManager.default.moveItem(at: zipTmpURL, to: stagedZip)

            // Verify SHA-256 when SHA256SUMS.txt is published with the release
            if let sumURL = release.checksumURL {
                let (sumData, sumResp) = try await URLSession.shared.data(from: sumURL)
                if let sh = sumResp as? HTTPURLResponse, (200...299).contains(sh.statusCode),
                   let sumText = String(data: sumData, encoding: .utf8),
                   let expectedHash = Self.extractChecksum(for: release.assetName, from: sumText) {
                    let actualHash = try Self.sha256Hex(of: stagedZip)
                    guard actualHash.lowercased() == expectedHash.lowercased() else {
                        try? FileManager.default.removeItem(at: stageDir)
                        state = .error(L10n.tr("安装包 SHA-256 校验失败，已中止更新", "SHA-256 checksum mismatch; update aborted"))
                        return
                    }
                }
            }

            state = .installing(version: release.version)

            let extractDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-xk", stagedZip.path, extractDir.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: stageDir)
                state = .error(L10n.tr("解压更新包失败", "Failed to extract update archive"))
                return
            }

            let newApp = extractDir.appendingPathComponent("Retunnel.app")
            let newExec = newApp.appendingPathComponent("Contents/MacOS/Retunnel")
            guard FileManager.default.isExecutableFile(atPath: newExec.path) else {
                try? FileManager.default.removeItem(at: stageDir)
                state = .error(L10n.tr("更新包内未找到有效的 Retunnel.app", "Valid Retunnel.app not found in archive"))
                return
            }

            // Gracefully shut down active SSH tunnels before swapping app bundle
            await beforeRestart()

            // Launch detached shell swapper: wait for current PID exit, atomically swap .app, relaunch
            let pid = ProcessInfo.processInfo.processIdentifier
            let helperScript = """
            PID="$1"
            OLD_APP="$2"
            NEW_APP="$3"
            STAGE_DIR="$4"
            BACKUP_APP="${OLD_APP}.prev.$$"
            i=0
            while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 80 ]; do
              sleep 0.1
              i=$((i + 1))
            done
            mv "$OLD_APP" "$BACKUP_APP" || exit 1
            if mv "$NEW_APP" "$OLD_APP"; then
              xattr -dr com.apple.quarantine "$OLD_APP" 2>/dev/null || true
              rm -rf "$BACKUP_APP" "$STAGE_DIR"
              open -n "$OLD_APP"
            else
              mv "$BACKUP_APP" "$OLD_APP" 2>/dev/null || true
              rm -rf "$STAGE_DIR"
              exit 1
            fi
            """
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", helperScript, "retunnel-updater", "\(pid)", bundleURL.path, newApp.path, stageDir.path]
            helper.standardInput = FileHandle.nullDevice
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()

            NSApp.terminate(nil)
        } catch {
            state = .error(L10n.tr("更新失败：\(error.localizedDescription)", "Update failed: \(error.localizedDescription)"))
        }
    }

    public nonisolated static func extractChecksum(for filename: String, from content: String) -> String? {
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let hash = String(parts[0])
            let name = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            if (name == filename || name.hasSuffix("/\(filename)")) && hash.count == 64 {
                return hash
            }
        }
        return nil
    }

    private static func sha256Hex(of fileURL: URL) throws -> String {
        let data = try Data(contentsOf: fileURL)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func pickAsset(from assets: [GitHubReleaseDTO.Asset]) -> GitHubReleaseDTO.Asset? {
        #if arch(arm64)
        let archKey = "arm64"
        #else
        let archKey = "x86_64"
        #endif
        let zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        return zips.first(where: { $0.name.lowercased().contains(archKey) })
            ?? zips.first(where: { $0.name.lowercased().contains("universal") })
            ?? zips.first
    }
}
