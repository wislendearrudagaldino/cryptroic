import Foundation

/// Writes a deliberately invalid cache_res bundle into the FF MAX container so
/// the next launch shows whether the game really reads that file: a crash, a
/// broken character or a fresh re-download proves the read; if nothing happens
/// the game is loading its bundles from somewhere else.
enum BundleProbeService {
    private static let bundleID = "com.dts.freefiremax"
    private static let relativeDirectory = "Documents/contentcache/Compulsory/ios/gameassetbundles"
    private static let backupFolder = "zm_probe_backup"
    private static let maxProbeSize: Int64 = 16 * 1024 * 1024

    static func toggle() -> String {
        guard let target = targetURL() else {
            log("probe: cache_res do FF MAX nao encontrado")
            return "cache_res NAO ENCONTRADO"
        }
        let name = target.lastPathComponent
        let fm = FileManager.default
        if let backup = backupURL(for: name), fm.fileExists(atPath: backup.path) {
            do {
                let data = try Data(contentsOf: backup)
                try data.write(to: target, options: .atomic)
                try? fm.removeItem(at: backup)
                log("probe: restaurado \(name) (\(data.count) B)")
                return "RESTAURADO \(data.count) B"
            } catch {
                log("probe: falha ao restaurar \(name): \(error.localizedDescription)")
                return "FALHA AO RESTAURAR"
            }
        }

        do {
            let attrs = try fm.attributesOfItem(atPath: target.path)
            guard let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0, size <= maxProbeSize else {
                log("probe: tamanho invalido para \(name)")
                return "TAMANHO INVALIDO"
            }
            let original = try Data(contentsOf: target)
            guard let backup = backupURL(for: name) else { return "SEM PASTA DE BACKUP" }
            try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try original.write(to: backup, options: .atomic)
            try Data(count: Int(size)).write(to: target, options: .atomic)
            log("probe: \(name) zerado (\(size) B), backup salvo — abra o FF MAX")
            return "ZERADO \(size) B — ABRA O FF MAX"
        } catch {
            log("probe: falha ao quebrar \(name): \(error.localizedDescription)")
            return "FALHA AO QUEBRAR"
        }
    }

    private static func targetURL() -> URL? {
        guard let path = ContainerStore.resolveAppContainerPath(bundleID: bundleID),
              ContainerStore.isApplicationContainerPath(path) else { return nil }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent(relativeDirectory, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        guard let name = names.first(where: { $0.hasPrefix("cache_res.") }) else { return nil }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    private static func backupURL(for name: String) -> URL? {
        let fm = FileManager.default
        guard let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        return documents
            .appendingPathComponent(backupFolder, isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }
}
