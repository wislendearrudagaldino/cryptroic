import CryptoKit
import Foundation

enum DevicePatchService {
    static func apply(project: PatchProject, targetBundleID: String? = nil) throws -> PatchTransactionReceipt {
        let activeProject = targetBundleID != nil ? remapProject(project, to: targetBundleID!) : project
        let bundleIDs = orderedBundleIdentifiers(in: activeProject)
        return try withResolvedContainers(bundleIDs: bundleIDs) { roots in
            let adaptedProject = adaptStaleTargets(activeProject, roots: roots)
            return try PatchTransaction.apply(
                project: adaptedProject,
                backupRoot: try PatchProjectLibrary.backupRootURL(),
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    /// Game content bundles are named after the SHA-1 of their content
    /// (`cache_res.<base64 sha1>~3D`). A game update ships a new bundle under a
    /// new name, so a patch that writes the old name lands on a file the game
    /// never loads. Pick the bundle that is actually in the container: a file
    /// whose name hash matches its own content is the genuine game bundle.
    private static func adaptStaleTargets(_ project: PatchProject, roots: [String: URL]) -> PatchProject {
        let fm = FileManager.default
        var adapted = project
        adapted.rules = project.rules.map { rule in
            guard let root = roots[rule.bundleID] else { return rule }
            let target = root.appendingPathComponent(rule.relativePath, isDirectory: false)
            let originalName = target.lastPathComponent
            let stem = originalName.split(separator: ".", maxSplits: 1).first.map(String.init) ?? originalName
            guard !stem.isEmpty else { return rule }

            var directory = target.deletingLastPathComponent()
            if !fm.fileExists(atPath: directory.path) {
                guard rule.relativePath.hasPrefix("Documents/contentcache/") else { return rule }
                // Some game builds keep Compulsory directly under Documents.
                let altRelative = "Documents/" + String(rule.relativePath.dropFirst("Documents/contentcache/".count))
                let altDirectory = root.appendingPathComponent(altRelative, isDirectory: false)
                    .deletingLastPathComponent()
                guard fm.fileExists(atPath: altDirectory.path) else { return rule }
                directory = altDirectory
            }

            guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return rule }
            let siblings = names.filter { $0.hasPrefix(stem + ".") && !$0.hasPrefix(".") }
            let genuine = siblings.filter { isContentAddressed(directory.appendingPathComponent($0)) }
            let targetExists = fm.fileExists(atPath: directory.appendingPathComponent(originalName).path)

            let chosen: String?
            if targetExists && genuine.contains(originalName) {
                chosen = originalName
            } else if genuine.count == 1 {
                chosen = genuine[0]
            } else if targetExists {
                chosen = originalName
            } else if siblings.count == 1 {
                chosen = siblings[0]
            } else {
                chosen = nil
            }
            guard let newName = chosen else { return rule }

            let directoryPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
            let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard directoryPath.hasPrefix(rootPrefix) else { return rule }
            let directoryRelative = String(directoryPath.dropFirst(rootPrefix.count))
            let newRelativePath = directoryRelative + newName
            if newRelativePath == rule.relativePath { return rule }

            var updated = rule
            updated.relativePath = newRelativePath
            updated.replacementFilename = newName
            log("patch: remap \(rule.relativePath) -> \(newRelativePath)")
            return updated
        }
        return adapted
    }

    /// True when the bundle filename's embedded SHA-1 equals the file content.
    static func isContentAddressed(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard let dot = name.firstIndex(of: ".") else { return false }
        let encoded = String(name[name.index(after: dot)...])
            .replacingOccurrences(of: "~2B", with: "+")
            .replacingOccurrences(of: "~2F", with: "/")
            .replacingOccurrences(of: "~3D", with: "=")
        guard let expected = Data(base64Encoded: encoded), expected.count == 20,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while true {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize()) == expected
    }

    private static func remapProject(_ project: PatchProject, to targetBundleID: String) -> PatchProject {
        guard targetBundleID.caseInsensitiveCompare("com.dts.freefireth") != .orderedSame else { return project }
        let sourceBundle = "com.dts.freefireth"

        let newRules = project.rules.map { rule -> PatchRule in
            var r = rule
            if r.bundleID.caseInsensitiveCompare(sourceBundle) == .orderedSame {
                r.bundleID = targetBundleID
                if r.relativePath.contains("com.dts.freefireth.plist") {
                    r.relativePath = r.relativePath.replacingOccurrences(of: "com.dts.freefireth.plist", with: "\(targetBundleID).plist")
                }
            }
            return r
        }

        let newDirectories = project.directories.map { dir -> PatchDirectory in
            var d = dir
            if d.bundleID.caseInsensitiveCompare(sourceBundle) == .orderedSame {
                d.bundleID = targetBundleID
            }
            return d
        }

        let newBundles = project.bundleIdentifiers.map { bid in
            bid.caseInsensitiveCompare(sourceBundle) == .orderedSame ? targetBundleID : bid
        }

        return PatchProject(
            id: project.id,
            name: project.name,
            createdAt: project.createdAt,
            updatedAt: project.updatedAt,
            bundleIdentifiers: newBundles.isEmpty ? [targetBundleID] : newBundles,
            directories: newDirectories,
            rules: newRules
        )
    }

    static func restore(receipt: PatchTransactionReceipt) throws {
        let bundleIDs = (try? PatchTransaction.requiredBundleIdentifiers(for: receipt)) ?? []
        var roots: [String: URL] = [:]
        for bundleID in bundleIDs {
            if let path = ContainerStore.resolveAppContainerPath(bundleID: bundleID),
               ContainerStore.isApplicationContainerPath(path) {
                roots[bundleID] = PatchPathValidator.canonicalFileURL(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        try PatchTransaction.restore(
            receipt: receipt,
            containerResolver: { bundleID in
                if let root = roots[bundleID] { return root }
                return URL(fileURLWithPath: NSTemporaryDirectory())
            }
        )
    }

    static func forceClearReceipt(projectID: UUID) {
        if let receipt = latestReceipt(projectID: projectID) {
            try? restore(receipt: receipt)
        }
        if let backupRoot = try? PatchProjectLibrary.backupRootURL() {
            let projectDirectory = backupRoot.appendingPathComponent(projectID.uuidString, isDirectory: true)
            try? FileManager.default.removeItem(at: projectDirectory)
        }
    }

    static func latestReceipt(projectID: UUID) -> PatchTransactionReceipt? {
        guard let backupRoot = try? PatchProjectLibrary.backupRootURL() else { return nil }
        return PatchTransaction.latestReceipt(projectID: projectID, backupRoot: backupRoot)
    }

    private static func orderedBundleIdentifiers(in project: PatchProject) -> [String] {
        project.allBundleIdentifiers
    }

    private static func withResolvedContainers<T>(
        bundleIDs: [String],
        operation: ([String: URL]) throws -> T
    ) throws -> T {
        var roots: [String: URL] = [:]

        for bundleID in bundleIDs {
            // Se o app nao estiver instalado, pula — nao lanca erro
            guard let path = ContainerStore.resolveAppContainerPath(bundleID: bundleID),
                  ContainerStore.isApplicationContainerPath(path) else {
                continue
            }
            roots[bundleID] = PatchPathValidator.canonicalFileURL(URL(fileURLWithPath: path, isDirectory: true))
        }

        // Se nenhum app foi encontrado, ai sim lanca erro
        guard !roots.isEmpty else {
            throw PatchPackageError.targetAppUnavailable(bundleIDs.first ?? "unknown")
        }

        return try operation(roots)
    }
}

/// Compact report of what the app can see inside the game containers: the
/// content bundle directories, the bundles the game loads right now and their
/// digests, plus the in-app log tail. Kept short so it can be pasted whole.
enum PatchDiagnostics {
    private static let otherPrefixes = ["shaders.", "optionalab_avatar_"]
    private static let maxHashedFileSize: Int64 = 12 * 1024 * 1024
    private static let hashBudgetBytes: Int64 = 40 * 1024 * 1024
    private static let maxCacheResListed = 12
    private static let maxVisitedDirs = 900

    final class CancelToken {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private final class HashBudget {
        private let lock = NSLock()
        private var remaining: Int64
        init(_ bytes: Int64) { remaining = bytes }
        func take(_ size: Int64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard size >= 0, size <= remaining else { return false }
            remaining -= size
            return true
        }
    }

    private final class WalkState {
        var visitedDirs = 0
    }

    static func report(
        exploitStatus: String,
        logTail: String,
        cancel: CancelToken,
        progress: @escaping (String) -> Void
    ) -> String {
        var lines: [String] = []
        let start = Date()
        func elapsed() -> String { String(format: "%.1fs", Date().timeIntervalSince(start)) }
        func emit(_ line: String) {
            lines.append(line)
            progress(lines.joined(separator: "\n"))
        }
        func stopped() -> Bool {
            guard cancel.isCancelled else { return false }
            emit("(cancelado em \(elapsed()))")
            return true
        }
        defer { progress(lines.joined(separator: "\n")) }

        emit("ZeroM$ DIAGNOSTICO")
        emit("iOS \(AppInfo.osVersion) (\(AppInfo.osBuild)) - \(AppInfo.machineName)")
        emit("agora: \(Date().formatted(date: .numeric, time: .standard))")
        emit("Exploit: \(exploitStatus)")
        let sandbox = KernelExploit.hasSandboxAccess()
        emit("Sandbox escape: \(sandbox ? "ATIVO" : "INATIVO")")
        if !sandbox {
            emit("(kexploit sem suporte neste iOS; instalacao segue pelo MCM)")
        }

        for bundleID in ["com.dts.freefiremax", "com.dts.freefireth"] {
            if stopped() { return lines.joined(separator: "\n") }
            emit("")
            emit("== \(bundleID) ==")
            emit("resolvendo container... [\(elapsed())]")
            let resolved = ContainerStore.resolveAppContainerPath(bundleID: bundleID)
            if stopped() { return lines.joined(separator: "\n") }
            guard let rawPath = resolved, ContainerStore.isApplicationContainerPath(rawPath) else {
                emit("container: NAO RESOLVIDO [\(elapsed())]")
                continue
            }
            let root = URL(fileURLWithPath: rawPath, isDirectory: true)
            emit("container: \(root.path) [\(elapsed())]")
            let documents = root.appendingPathComponent("Documents", isDirectory: true)
            emit("Documents: \(namesPreview(of: documents))")
            if stopped() { return lines.joined(separator: "\n") }

            let searchRoots = [
                documents,
                root.appendingPathComponent("Library/Caches", isDirectory: true)
            ]
            var dirs: [URL] = []
            for searchRoot in searchRoots {
                dirs.append(contentsOf: findBundleDirs(under: searchRoot, depth: 0, state: WalkState()))
            }
            if stopped() { return lines.joined(separator: "\n") }

            if dirs.isEmpty {
                emit("gameassetbundles: NAO ENCONTRADO")
                continue
            }
            let budget = HashBudget(hashBudgetBytes)
            for dir in dirs {
                let contents = listBundles(in: dir, budget: budget)
                let emptyOnly = contents.count == 1 && (contents[0].hasPrefix("(vazio)") || contents[0].hasPrefix("outros:"))
                if emptyOnly { continue }
                emit("")
                emit("-- \(relative(dir, root: root)) [\(elapsed())] --")
                for line in contents {
                    if stopped() { return lines.joined(separator: "\n") }
                    emit(line)
                }
            }

            let contentcache = documents.appendingPathComponent("contentcache", isDirectory: true)
            let compulsoryIOS = contentcache.appendingPathComponent("Compulsory/ios", isDirectory: true)
            emit("")
            emit("-- arquivos soltos: contentcache/ e Compulsory/ios/ --")
            for line in shallowFiles(in: contentcache) { emit(line) }
            for line in shallowFiles(in: compulsoryIOS) { emit(line) }
            emit("-- assetindexer em contentcache --")
            let indexers = findNamedFiles(under: contentcache, prefix: "assetindexer", depth: 0)
            if indexers.isEmpty {
                emit("(nenhum)")
            } else {
                for url in indexers.prefix(8) {
                    emit("\(relative(url, root: root))  \(fileSummary(url))")
                }
            }
            emit("-- arquivos com 'bone_Head' em contentcache --")
            let skeletonHits = scanForSkeleton(in: contentcache, root: root, cancel: cancel)
            if skeletonHits.isEmpty {
                emit("(nenhum)")
            } else {
                for line in skeletonHits.prefix(20) { emit(line) }
                if skeletonHits.count > 20 { emit("... +\(skeletonHits.count - 20) arquivos") }
            }
        }

        emit("")
        emit("-- BACKUPS --")
        if let backupRoot = try? PatchProjectLibrary.backupRootURL() {
            let files = backupFiles(under: backupRoot, depth: 0)
            if files.isEmpty {
                emit("(vazio)")
            } else {
                for url in files.prefix(12) {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
                    let digest = (size > 0 && size <= maxHashedFileSize) ? "sha256=\(sha256Prefix(url)) sha1=\(sha1Prefix(url))" : "(sem hash)"
                    emit("\(url.lastPathComponent)  \(size) B  \(digest)")
                }
                if files.count > 12 {
                    emit("... +\(files.count - 12) backups")
                }
            }
        } else {
            emit("(sem acesso)")
        }

        emit("")
        emit("-- LOG --")
        let trimmedLog = logTail.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedLog.isEmpty {
            emit("(sem entradas)")
        } else {
            for line in trimmedLog.split(separator: "\n", omittingEmptySubsequences: true).suffix(25) {
                emit(String(line))
            }
        }
        emit("fim [\(elapsed())]")
        return lines.joined(separator: "\n")
    }

    private static func namesPreview(of dir: URL) -> String {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return "ilegivel"
        }
        let visible = names.filter { !$0.hasPrefix(".") }.sorted()
        if visible.isEmpty { return "(vazio)" }
        let shown = visible.prefix(12).joined(separator: ", ")
        return visible.count > 12 ? "\(shown), ... (\(visible.count))" : shown
    }

    private static func findBundleDirs(under dir: URL, depth: Int, state: WalkState) -> [URL] {
        guard depth <= 6, state.visitedDirs < maxVisitedDirs else { return [] }
        state.visitedDirs += 1
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var found: [URL] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            guard isDir.boolValue else { continue }
            if name == "gameassetbundles" {
                found.append(url)
            } else {
                found.append(contentsOf: findBundleDirs(under: url, depth: depth + 1, state: state))
            }
            if state.visitedDirs >= maxVisitedDirs { break }
        }
        return found
    }

    private static func listBundles(in dir: URL, budget: HashBudget) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return ["ilegivel"] }
        var out: [String] = []
        var subdirs: [String] = []
        var others: [String: Int] = [:]
        var cacheResSeen = 0
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                subdirs.append(name)
                continue
            }
            let isCacheRes = name.hasPrefix("cache_res.")
            let isIndexer = name.hasPrefix("assetindexer")
            if !isCacheRes && !isIndexer {
                if let match = otherPrefixes.first(where: { name.hasPrefix($0) }) {
                    others[match, default: 0] += 1
                }
                continue
            }
            if isCacheRes {
                cacheResSeen += 1
                guard cacheResSeen <= maxCacheResListed else { continue }
            }
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
            let modified = (attrs?[.modificationDate] as? Date)?.formatted(date: .numeric, time: .shortened) ?? "?"
            if size > 0, size <= maxHashedFileSize, budget.take(size) {
                let digest = sha256Prefix(url)
                let genuine = DevicePatchService.isContentAddressed(url) ? "nome=ok" : "nome=MISMATCH"
                out.append("\(name)  \(size) B  \(digest)  \(genuine)  mod=\(modified)")
            } else {
                out.append("\(name)  \(size) B  (sem hash)  mod=\(modified)")
            }
        }
        if cacheResSeen > maxCacheResListed {
            out.append("... +\(cacheResSeen - maxCacheResListed) cache_res")
        }
        if !others.isEmpty {
            let summary = others.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
            out.append("outros: \(summary)")
        }
        if !subdirs.isEmpty {
            out.append("subpastas: \(subdirs.sorted().joined(separator: ", "))")
        }
        if out.isEmpty { out.append("(vazio)") }
        return out
    }

    private static let skeletonNeedle = Data("bone_Head".utf8)
    private static let maxScanFileSize: Int64 = 256 * 1024 * 1024
    private static let scanByteBudget: Int64 = 1200 * 1024 * 1024

    /// Lists the files under the content cache that carry the character
    /// skeleton name, i.e. the bundles that define the hit capsules the game
    /// actually uses. The patch targets cache_res at the bundle root; if the
    /// game loads the skeleton from another file, this is where it shows.
    private static func scanForSkeleton(in root: URL, root containerRoot: URL, cancel: CancelToken) -> [String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var budget = scanByteBudget
        var out: [String] = []
        for case let url as URL in enumerator {
            if cancel.isCancelled { break }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true,
                  let size = values?.fileSize, size > 0,
                  Int64(size) <= maxScanFileSize, Int64(size) <= budget else { continue }
            budget -= Int64(size)
            guard let hits = countOccurrences(of: skeletonNeedle, in: url), hits > 0 else { continue }
            out.append("\(relative(url, root: containerRoot))  \(size) B  hits=\(hits)  sha256=\(sha256Prefix(url))")
        }
        return out
    }

    private static func countOccurrences(of needle: Data, in url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let chunkSize = 4 << 20
        let overlap = needle.count - 1
        var tail = Data()
        var count = 0
        while true {
            let chunk = (try? handle.read(upToCount: chunkSize)) ?? Data()
            if chunk.isEmpty { break }
            var window = Data(tail)
            window.append(chunk)
            var cursor = window.startIndex
            while cursor < window.endIndex,
                  let range = window.range(of: needle, options: [], in: cursor..<window.endIndex) {
                count += 1
                cursor = range.lowerBound + 1
            }
            tail = window.suffix(overlap)
        }
        return count
    }

    private static func shallowFiles(in dir: URL, limit: Int = 20) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return ["ilegivel"] }
        let files = names.filter { !$0.hasPrefix(".") && !fm.fileExists(atPath: dir.appendingPathComponent($0).path, isDirectory: nil) }
        if files.isEmpty { return ["(sem arquivos)"] }
        var out = files.sorted().prefix(limit).map { name in
            "\(name)  \(fileSummary(dir.appendingPathComponent(name)))"
        }
        if files.count > limit { out.append("... +\(files.count - limit) arquivos") }
        return out
    }

    private static func fileSummary(_ url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        return "\(size) B  sha256=\(size > 0 && size <= maxHashedFileSize ? sha256Prefix(url) : "?")"
    }

    private static func findNamedFiles(under dir: URL, prefix: String, depth: Int) -> [URL] {
        guard depth <= 6 else { return [] }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var found: [URL] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                if name == "gameassetbundles" { continue }
                found.append(contentsOf: findNamedFiles(under: url, prefix: prefix, depth: depth + 1))
            } else if name.hasPrefix(prefix) {
                found.append(url)
            }
        }
        return found
    }

    private static func backupFiles(under dir: URL, depth: Int) -> [URL] {
        guard depth <= 3 else { return [] }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var files: [URL] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                files.append(contentsOf: backupFiles(under: url, depth: depth + 1))
            } else {
                files.append(url)
            }
        }
        return files
    }

    private static func sha1Prefix(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "erro-leitura" }
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while true {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Prefix(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "erro-leitura" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func relative(_ url: URL, root: URL) -> String {
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.path
    }
}
