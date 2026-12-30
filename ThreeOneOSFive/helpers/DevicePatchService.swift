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

/// Text report of what the app can actually see inside the game containers:
/// directory layout, the content bundles the game is loading right now, and
/// their digests. Used to tell a stale bundle name from a game re-download.
enum PatchDiagnostics {
    private static let bundlePrefixes = ["cache_res.", "shaders.", "optionalab_avatar_"]

    static func report(exploitStatus: String) -> String {
        var lines: [String] = []
        lines.append("ZeroM$ DIAGNOSTICO")
        lines.append("iOS \(AppInfo.osVersion) (\(AppInfo.osBuild)) — \(AppInfo.machineName)")
        lines.append("Exploit: \(exploitStatus)")
        lines.append("Sandbox escape: \(KernelExploit.hasSandboxAccess() ? "ATIVO" : "INATIVO")")

        for bundleID in ["com.dts.freefiremax", "com.dts.freefireth"] {
            lines.append("")
            lines.append("== \(bundleID) ==")
            guard let rawPath = ContainerStore.resolveAppContainerPath(bundleID: bundleID),
                  ContainerStore.isApplicationContainerPath(rawPath) else {
                lines.append("container: NAO RESOLVIDO")
                continue
            }
            let root = URL(fileURLWithPath: rawPath, isDirectory: true)
            let documents = root.appendingPathComponent("Documents", isDirectory: true)
            lines.append("container: \(root.path)")
            lines.append(contentsOf: describe(documents, label: "Documents", depth: 0))
            let bundleDirs = findBundleDirs(under: documents, depth: 0)
            if bundleDirs.isEmpty {
                lines.append("gameassetbundles: NAO ENCONTRADO")
            }
            for dir in bundleDirs {
                lines.append("")
                lines.append("-- \(relative(dir, root: root)) --")
                lines.append(contentsOf: listBundles(in: dir))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func describe(_ dir: URL, label: String, depth: Int) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else {
            return ["\(label): ilegivel"]
        }
        var out: [String] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                out.append("\(label)/\(name)/")
                if depth < 2 { out.append(contentsOf: describe(url, label: "\(label)/\(name)", depth: depth + 1)) }
            } else {
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
                out.append("\(label)/\(name)  \(size) B")
            }
        }
        return out
    }

    private static func findBundleDirs(under dir: URL, depth: Int) -> [URL] {
        guard depth <= 6 else { return [] }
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
                found.append(contentsOf: findBundleDirs(under: url, depth: depth + 1))
            }
        }
        return found
    }

    private static func listBundles(in dir: URL) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return ["ilegivel"] }
        var out: [String] = []
        var subdirs: [String] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                subdirs.append(name)
                continue
            }
            let interesting = bundlePrefixes.contains { name.hasPrefix($0) }
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
            if interesting {
                let digest = sha256Prefix(url)
                let genuine = DevicePatchService.isContentAddressed(url) ? "nome=ok" : "nome=MISMATCH"
                out.append("\(name)  \(size) B  sha256=\(digest)  \(genuine)")
            } else {
                out.append("\(name)  \(size) B")
            }
        }
        if out.count > 80 {
            out = Array(out.prefix(80)) + ["... (\(out.count - 80) arquivos omitidos)"]
        }
        if !subdirs.isEmpty { out.append("subpastas: \(subdirs.joined(separator: ", "))") }
        return out
    }

    private static func sha256Prefix(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "erro" }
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
