import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

struct ModManifest: Hashable {
    var title: String?
    var author: String?
    var version: String?
}

struct ModEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let url: URL
    let isDirectory: Bool
    var isEnabled: Bool
    var sizeBytes: Int64
    var manifest: ModManifest

    var displayTitle: String {
        let trimmed = manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? name : trimmed
    }

    var metadataSummary: String {
        var parts: [String] = []
        if let version = manifest.version, !version.isEmpty { parts.append("v\(version)") }
        if let author = manifest.author, !author.isEmpty { parts.append("by \(author)") }
        parts.append(isDirectory ? "Folder" : ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))
        return parts.joined(separator: " • ")
    }
}

enum ModStatusFilter: String, CaseIterable, Identifiable {
    case all = "All", enabled = "Enabled", disabled = "Disabled", folders = "Folders", archives = "Archives"
    var id: String { rawValue }
}

struct ModWebHit: Identifiable, Hashable {
    let id: String
    let title: String
    let link: URL
    let snippet: String
}

enum ModDiscoverySource: String, CaseIterable, Identifiable {
    case all = "All Web", github = "GitHub", nexus = "Nexus Mods"
    var id: String { rawValue }
    func siteClause() -> String? {
        switch self {
        case .all: nil
        case .github: "site:github.com"
        case .nexus: "site:nexusmods.com"
        }
    }
}

struct ReleaseChecksumAsset: Hashable {
    let name: String
    let downloadURL: URL
}

struct ReleaseZipAsset: Identifiable, Hashable {
    let id: String
    let repo: String
    let tagName: String
    let releaseName: String
    let assetName: String
    let downloadURL: URL
    let sizeBytes: Int64
    let publishedAt: String
    var checksumAsset: ReleaseChecksumAsset?
}

enum GoogleHookError: LocalizedError {
    case missingCredentials, badResponse(Int)
    var errorDescription: String? {
        switch self {
        case .missingCredentials: "Set GOOGLE_CSE_API_KEY and GOOGLE_CSE_CX (or save in UserDefaults)."
        case .badResponse(let code): "Google search hook returned HTTP \(code)."
        }
    }
}

enum GitHubReleaseError: LocalizedError {
    case invalidRepo(String), badResponse(Int, String), noZipAssets(String)
    case missingChecksumAsset(String), invalidChecksumFormat(String)
    case checksumMismatch(asset: String, expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .invalidRepo(let raw): "Expected GitHub owner/repo or URL, got: \(raw)"
        case .badResponse(let code, let body): "GitHub Releases API returned HTTP \(code): \(body)"
        case .noZipAssets(let repo): "No .zip release assets found for \(repo)."
        case .missingChecksumAsset(let asset): "Missing matching .sha256 release asset for \(asset)."
        case .invalidChecksumFormat(let name): "Could not parse SHA-256 digest from \(name)."
        case .checksumMismatch(let asset, let expected, let actual):
            "SHA-256 mismatch for \(asset): expected \(expected.prefix(12))…, got \(actual.prefix(12))…."
        }
    }
}

struct GoogleModLookupService {
    let apiKey: String
    let searchEngineID: String

    static func fromEnvironmentOrDefaults() -> GoogleModLookupService {
        let env = ProcessInfo.processInfo.environment
        let defaults = UserDefaults.standard
        return GoogleModLookupService(
            apiKey: env["GOOGLE_CSE_API_KEY"] ?? defaults.string(forKey: "GoogleCSEAPIKey") ?? "",
            searchEngineID: env["GOOGLE_CSE_CX"] ?? defaults.string(forKey: "GoogleCSECX") ?? ""
        )
    }

    func searchCatalog(query: String, source: ModDiscoverySource = .all, maxResults: Int = 10) async throws -> [ModWebHit] {
        guard !apiKey.isEmpty, !searchEngineID.isEmpty else { throw GoogleHookError.missingCredentials }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var parts = ["\"Dirt Town\" mod", trimmed]
        if let site = source.siteClause() { parts.append(site) }
        var components = URLComponents(string: "https://www.googleapis.com/customsearch/v1")!
        components.queryItems = [
            URLQueryItem(name: "key", value: apiKey),
            URLQueryItem(name: "cx", value: searchEngineID),
            URLQueryItem(name: "q", value: parts.joined(separator: " ")),
            URLQueryItem(name: "num", value: String(min(max(maxResults, 1), 10)))
        ]
        guard let url = components.url else { return [] }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw GoogleHookError.badResponse(http.statusCode)
        }
        let decoded = try JSONDecoder().decode(CSEPayload.self, from: data)
        return (decoded.items ?? []).compactMap { item in
            guard let linkStr = item.link, let link = URL(string: linkStr) else { return nil }
            return ModWebHit(id: linkStr, title: item.title ?? linkStr, link: link, snippet: item.snippet ?? "")
        }
    }

    private struct CSEPayload: Decodable { let items: [CSEItem]? }
    private struct CSEItem: Decodable { let title: String?; let link: String?; let snippet: String? }
}

struct GitHubReleaseService {
    let token: String?

    static func fromEnvironmentOrDefaults() -> GitHubReleaseService {
        let env = ProcessInfo.processInfo.environment
        let defaults = UserDefaults.standard
        let raw = env["GITHUB_TOKEN"] ?? defaults.string(forKey: "GitHubAPIToken") ?? ""
        return GitHubReleaseService(token: raw.isEmpty ? nil : raw)
    }

    static func parseOwnerRepo(from input: String) -> String? {
        let cleaned = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://github.com/", with: "")
            .replacingOccurrences(of: "http://github.com/", with: "")
        let parts = (cleaned.components(separatedBy: "?").first ?? cleaned).split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        return "\(parts[0])/\(parts[1].replacingOccurrences(of: ".git", with: ""))"
    }

    func fetchZipAssets(for repoOrURL: String, limitReleases: Int = 5) async throws -> [ReleaseZipAsset] {
        guard let repo = Self.parseOwnerRepo(from: repoOrURL) else { throw GitHubReleaseError.invalidRepo(repoOrURL) }
        var components = URLComponents(string: "https://api.github.com/repos/\(repo)/releases")!
        components.queryItems = [URLQueryItem(name: "per_page", value: String(min(max(limitReleases, 1), 30)))]
        var request = URLRequest(url: components.url!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DirtTownLoaderGUI/0.1", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw GitHubReleaseError.badResponse(http.statusCode, String(data: data.prefix(240), encoding: .utf8) ?? "")
        }
        let releases = try JSONDecoder().decode([GHRelease].self, from: data)
        var assets: [ReleaseZipAsset] = []
        for release in releases {
            let tag = release.tag_name ?? "untagged"
            let list = release.assets ?? []
            for asset in list {
                guard let name = asset.name, name.lowercased().hasSuffix(".zip"),
                      let rawURL = asset.browser_download_url, let dlURL = URL(string: rawURL) else { continue }
                assets.append(ReleaseZipAsset(
                    id: "\(repo)|\(tag)|\(name)", repo: repo, tagName: tag,
                    releaseName: release.name ?? tag, assetName: name, downloadURL: dlURL,
                    sizeBytes: asset.size ?? 0, publishedAt: release.published_at ?? "",
                    checksumAsset: Self.matchChecksumAsset(for: name, in: list)
                ))
            }
        }
        if assets.isEmpty { throw GitHubReleaseError.noZipAssets(repo) }
        return assets
    }

    func downloadAndVerifyZipAsset(_ asset: ReleaseZipAsset, to modsURL: URL, requireChecksum: Bool = true) async throws -> URL {
        let expected: String?
        if requireChecksum || asset.checksumAsset != nil {
            expected = try await fetchExpectedSHA256(for: asset)
        } else {
            expected = nil
        }
        try FileManager.default.createDirectory(at: modsURL, withIntermediateDirectories: true)
        let (tempURL, response) = try await URLSession.shared.download(from: asset.downloadURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw GitHubReleaseError.badResponse(http.statusCode, "Asset download failed.")
        }
        let dest = modsURL.appendingPathComponent(asset.assetName)
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: tempURL, to: dest)
        if let expected {
            let actual = try Self.sha256Hex(of: dest)
            guard actual == expected else {
                try? fm.removeItem(at: dest)
                throw GitHubReleaseError.checksumMismatch(asset: asset.assetName, expected: expected, actual: actual)
            }
        }
        return dest
    }

    private func fetchExpectedSHA256(for asset: ReleaseZipAsset) async throws -> String {
        guard let checksum = asset.checksumAsset else { throw GitHubReleaseError.missingChecksumAsset(asset.assetName) }
        let (data, response) = try await URLSession.shared.data(from: checksum.downloadURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw GitHubReleaseError.badResponse(http.statusCode, "Checksum fetch failed.")
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        guard let digest = Self.parseExpectedSHA256(from: text, targetAssetName: asset.assetName) else {
            throw GitHubReleaseError.invalidChecksumFormat(checksum.name)
        }
        return digest
    }

    private static func matchChecksumAsset(for zipName: String, in list: [GHAsset]) -> ReleaseChecksumAsset? {
        let lowerZip = zipName.lowercased()
        let base = (zipName as NSString).deletingPathExtension.lowercased()
        let matches: [(GHAsset, Int)] = list.compactMap { item in
            guard let name = item.name, let raw = item.browser_download_url, let url = URL(string: raw) else { return nil }
            let lower = name.lowercased()
            if lower == "\(lowerZip).sha256" || lower == "\(lowerZip).sha256sum" { return (item, 0) }
            if lower == "\(base).sha256" || lower == "\(base).sha256sum" { return (item, 1) }
            if lower.contains("sha256") && (lower.hasSuffix(".txt") || lower.hasSuffix(".sha256")) { return (item, 2) }
            _ = url
            return nil
        }
        guard let best = matches.min(by: { $0.1 < $1.1 })?.0,
              let name = best.name, let raw = best.browser_download_url, let url = URL(string: raw) else { return nil }
        return ReleaseChecksumAsset(name: name, downloadURL: url)
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func parseExpectedSHA256(from text: String, targetAssetName: String) -> String? {
        let lines = text.components(separatedBy: .newlines)
        for line in lines where line.lowercased().contains(targetAssetName.lowercased()) {
            if let d = extractHex(from: line) { return d }
        }
        for line in lines { if let d = extractHex(from: line) { return d } }
        return nil
    }

    private static func extractHex(from line: String) -> String? {
        for token in line.split(whereSeparator: { $0.isWhitespace || $0 == "=" || $0 == ":" }) {
            let c = token.trimmingCharacters(in: CharacterSet(charactersIn: "()*[]"))
            if c.count == 64, c.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) }) {
                return c.lowercased()
            }
        }
        return nil
    }

    private struct GHRelease: Decodable { let tag_name: String?; let name: String?; let published_at: String?; let assets: [GHAsset]? }
    private struct GHAsset: Decodable { let name: String?; let browser_download_url: String?; let size: Int64? }
}

struct ModArchiveService {
    private let fm = FileManager.default

    func installZipArchive(_ zipURL: URL, into modsURL: URL) throws -> URL {
        try fm.createDirectory(at: modsURL, withIntermediateDirectories: true)
        let staging = fm.temporaryDirectory.appendingPathComponent("DirtTownExtract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", "--noqtn", zipURL.path, staging.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw NSError(domain: "ModArchive", code: Int(proc.terminationStatus)) }

        let entries = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]))?
            .filter { $0.lastPathComponent != "__MACOSX" } ?? []
        let modRoot = (entries.count == 1 && ((try? entries[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)) ? entries[0] : staging
        let dest = modsURL.appendingPathComponent(modRoot.lastPathComponent, isDirectory: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: modRoot, to: dest)
        if zipURL.deletingLastPathComponent().standardizedFileURL == modsURL.standardizedFileURL {
            try? fm.removeItem(at: zipURL)
        }
        return dest
    }
}

@MainActor
final class LoaderViewModel: ObservableObject {
    @Published var gameDirURL: URL?
    @Published var mods: [ModEntry] = []
    @Published var searchQuery = ""
    @Published var statusFilter: ModStatusFilter = .all
    @Published var selectedModIDs: Set<String> = []
    @Published var logText = ""
    @Published var statusMessage = "Select your Dirt Town folder to start."
    @Published var discoveryQuery = ""
    @Published var discoverySource: ModDiscoverySource = .all
    @Published var discoveryResults: [ModWebHit] = []
    @Published var repoInput = ""
    @Published var releaseAssets: [ReleaseZipAsset] = []
    @Published var requireReleaseChecksum = true

    private let fm = FileManager.default
    private let archiveService = ModArchiveService()

    var modsURL: URL? { gameDirURL?.appendingPathComponent("mods", isDirectory: true) }
    var logURL: URL? { modsURL?.appendingPathComponent("modloader.log", isDirectory: false) }

    var filteredMods: [ModEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return mods.filter { mod in
            let matches: Bool = switch statusFilter {
            case .all: true
            case .enabled: mod.isEnabled
            case .disabled: !mod.isEnabled
            case .folders: mod.isDirectory
            case .archives: !mod.isDirectory
            }
            guard matches else { return false }
            guard !q.isEmpty else { return true }
            let hay = [mod.name, mod.url.lastPathComponent, mod.manifest.title ?? "", mod.manifest.author ?? "", mod.manifest.version ?? ""].joined(separator: " ")
            return hay.localizedCaseInsensitiveContains(q)
        }
    }

    init() {
        if let saved = UserDefaults.standard.string(forKey: "DirtTownGameDir") {
            gameDirURL = URL(fileURLWithPath: saved)
            refresh()
        }
    }

    func pickGameFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url {
            gameDirURL = url
            UserDefaults.standard.set(url.path, forKey: "DirtTownGameDir")
            refresh()
        }
    }

    func refresh() {
        guard let modsURL else { return }
        try? fm.createDirectory(at: modsURL, withIntermediateDirectories: true)
        let urls = (try? fm.contentsOfDirectory(at: modsURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        mods = urls.compactMap { url in
            let filename = url.lastPathComponent
            if filename == "modloader.log" { return nil }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = values?.isDirectory ?? false
            let disabled = filename.hasPrefix("_")
            let cleanName = disabled ? String(filename.dropFirst()) : filename
            return ModEntry(id: url.path, name: cleanName, url: url, isDirectory: isDir, isEnabled: !disabled,
                            sizeBytes: Int64(values?.fileSize ?? 0), manifest: parseManifest(at: url, isDirectory: isDir))
        }.sorted { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        loadLog()
    }

    func toggleMod(_ mod: ModEntry) {
        guard let modsURL else { return }
        let cur = mod.url.lastPathComponent
        let next = mod.isEnabled ? "_\(cur)" : String(cur.dropFirst())
        try? fm.moveItem(at: mod.url, to: modsURL.appendingPathComponent(next))
        refresh()
    }

    func loadLog() {
        guard let logURL, let raw = try? String(contentsOf: logURL, encoding: .utf8) else {
            logText = "No modloader.log found yet."
            return
        }
        logText = raw
    }

    func searchModsOnline() {
        let q = discoveryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let hook = GoogleModLookupService.fromEnvironmentOrDefaults()
        Task {
            do {
                discoveryResults = try await hook.searchCatalog(query: q, source: discoverySource)
                statusMessage = "Found \(discoveryResults.count) result(s)."
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    func fetchGitHubReleaseZips(from overrideRepo: String? = nil) {
        let src = (overrideRepo ?? repoInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return }
        let service = GitHubReleaseService.fromEnvironmentOrDefaults()
        Task {
            do {
                releaseAssets = try await service.fetchZipAssets(for: src)
                statusMessage = "Found \(releaseAssets.count) .zip asset(s)."
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    func downloadReleaseAssetToMods(_ asset: ReleaseZipAsset) {
        guard let modsURL else { return }
        let service = GitHubReleaseService.fromEnvironmentOrDefaults()
        Task {
            do {
                let zipURL = try await service.downloadAndVerifyZipAsset(asset, to: modsURL, requireChecksum: requireReleaseChecksum)
                let installed = try archiveService.installZipArchive(zipURL, into: modsURL)
                refresh()
                statusMessage = "Installed \(installed.lastPathComponent)."
            } catch {
                refresh()
                statusMessage = error.localizedDescription
            }
        }
    }

    private func parseManifest(at url: URL, isDirectory: Bool) -> ModManifest {
        guard isDirectory else { return ModManifest() }
        let manifestURL = url.appendingPathComponent("mod.toml")
        guard let raw = try? String(contentsOf: manifestURL, encoding: .utf8) else { return ModManifest() }
        var map: [String: String] = [:]
        for lineRaw in raw.components(separatedBy: .newlines) {
            let line = lineRaw.split(separator: "#", maxSplits: 1).first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if v.count >= 2 && ((v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'"))) {
                v = String(v.dropFirst().dropLast())
            }
            if ["title", "author", "version"].contains(k) && !v.isEmpty { map[k] = v }
        }
        return ModManifest(title: map["title"], author: map["author"], version: map["version"])
    }
}

struct ContentView: View {
    @StateObject private var vm = LoaderViewModel()

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(vm.gameDirURL?.path ?? "No game folder selected").font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose Folder") { vm.pickGameFolder() }
                }
                HStack {
                    TextField("Search mods…", text: $vm.searchQuery).textFieldStyle(.roundedBorder)
                    Picker("Filter", selection: $vm.statusFilter) {
                        ForEach(ModStatusFilter.allCases) { f in Text(f.rawValue).tag(f) }
                    }.frame(width: 110)
                }
                List(selection: $vm.selectedModIDs) {
                    ForEach(vm.filteredMods) { mod in
                        Toggle(isOn: Binding(get: { mod.isEnabled }, set: { _ in vm.toggleMod(mod) })) {
                            VStack(alignment: .leading) {
                                Text(mod.displayTitle).fontWeight(.medium)
                                Text(mod.metadataSummary).font(.caption2).foregroundStyle(.secondary)
                            }
                        }.tag(mod.id)
                    }
                }
            }.padding().frame(minWidth: 360)

            TabView {
                ScrollView {
                    Text(vm.logText).font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
                }.padding().tabItem { Label("Log", systemImage: "doc.text") }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("GitHub owner/repo", text: $vm.repoInput).textFieldStyle(.roundedBorder)
                        Toggle("Require .sha256", isOn: $vm.requireReleaseChecksum)
                        Button("Fetch Zips") { vm.fetchGitHubReleaseZips() }
                    }
                    List(vm.releaseAssets) { asset in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(asset.assetName).fontWeight(.medium)
                                Text("\(asset.repo) • \(asset.tagName) • \(asset.checksumAsset == nil ? "no sha256" : "sha256")").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Download") { vm.downloadReleaseAssetToMods(asset) }
                        }
                    }
                    HStack {
                        TextField("Google CSE keyword search…", text: $vm.discoveryQuery).textFieldStyle(.roundedBorder)
                        Picker("Source", selection: $vm.discoverySource) {
                            ForEach(ModDiscoverySource.allCases) { s in Text(s.rawValue).tag(s) }
                        }.frame(width: 110)
                        Button("Search") { vm.searchModsOnline() }
                    }
                    List(vm.discoveryResults) { hit in
                        HStack {
                            Link(hit.title, destination: hit.link)
                            Spacer()
                            if hit.link.host()?.contains("github.com") == true {
                                Button("Releases") { vm.fetchGitHubReleaseZips(from: hit.link.absoluteString) }
                            }
                        }
                    }
                }.padding().tabItem { Label("Discover", systemImage: "globe") }
            }.frame(minWidth: 380)
        }
        .safeAreaInset(edge: .bottom) {
            HStack { Text(vm.statusMessage).font(.caption).foregroundStyle(.secondary); Spacer() }
                .padding(.horizontal).padding(.vertical, 6).background(.bar)
        }
    }
}

@main
struct DirtTownLoaderGUIApp: App {
    var body: some Scene {
        WindowGroup("Dirt Town Mac Loader") { ContentView() }
    }
}
