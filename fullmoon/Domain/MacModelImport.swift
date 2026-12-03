// Created by Sébastien DAGUIN

#if os(macOS)
import Darwin
import Foundation
#if canImport(HuggingFace)
import HuggingFace
#endif

/// Reads only the revision selected by the local Hub repository's refs/main.
actor MacModelImport {
    static let modelID = "mlx-community/gpt-oss-20b-MXFP4-Q8"
    static let repositoryName = "models--" + modelID.replacingOccurrences(of: "/", with: "--")
    private static let worker = MacModelImport()

    static var suggestedRepositoryURL: URL {
        // The sandbox may report the app container as NSHomeDirectory(). The CLI uses the account home.
        var entry = passwd()
        var pointer: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(16_384, sysconf(_SC_GETPW_R_SIZE_MAX)))
        let home = buffer.withUnsafeMutableBufferPointer { scratch -> URL? in
            guard getpwuid_r(getuid(), &entry, scratch.baseAddress, scratch.count, &pointer) == 0,
                  pointer != nil, let directory = entry.pw_dir else { return nil }
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        } ?? FileManager.default.homeDirectory(forUser: NSUserName()) ?? URL.homeDirectory
        return home.appendingPathComponent(".cache/huggingface/hub").appendingPathComponent(repositoryName)
    }

    #if canImport(HuggingFace)
    static func prepareForLoading() async throws {
        try await prepareForLoading(from: suggestedRepositoryURL, into: HubCache.default.cacheDirectory)
    }

    static func install(from repository: URL) async throws {
        try await install(from: repository, into: HubCache.default.cacheDirectory)
    }
    #endif

    static func prepareForLoading(from repository: URL, into cache: URL) async throws {
        try await worker.prepare(repository: repository, cache: cache)
    }

    static func install(from repository: URL, into cache: URL) async throws {
        try await worker.install(repository, cache: cache)
    }

    private func install(_ selectedURL: URL, cache: URL) throws {
        let repository = selectedURL.resolvingSymlinksInPath().standardizedFileURL
        guard repository.lastPathComponent == Self.repositoryName else { throw ImportError.invalidRepository }
        let revision = try revision(in: repository)
        let snapshot = "snapshots/" + revision
        let files = try modelFiles(snapshot: snapshot, in: repository)
        let target = cache.appendingPathComponent(Self.repositoryName)
        if target.resolvingSymlinksInPath().standardizedFileURL == repository { return }
        let manager = FileManager.default
        let destination = target.appendingPathComponent(snapshot)
        let refs = target.appendingPathComponent("refs")
        let snapshots = destination.deletingLastPathComponent()
        try manager.createDirectory(at: refs, withIntermediateDirectories: true)
        try manager.createDirectory(at: snapshots, withIntermediateDirectories: true)
        let staging = snapshots.appendingPathComponent(".import-" + UUID().uuidString)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        for (name, file) in files {
            try Task.checkCancellation()
            try copy(file, to: staging.appendingPathComponent(name))
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
            // Keep auxiliary cached files. The staged directory is a sibling, so relative Hub links stay valid.
            for name in try manager.contentsOfDirectory(atPath: destination.path)
            where files[name] == nil && !name.hasSuffix(".safetensors") {
                try manager.copyItem(at: destination.appendingPathComponent(name),
                                     to: staging.appendingPathComponent(name))
            }
            // Readers holding refs/main see either the original directory or all of the new files together.
            guard renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
        try revision.write(to: refs.appendingPathComponent("main"), atomically: true, encoding: .utf8)
    }

    private func revision(in repository: URL) throws -> String {
        let data = try smallFile(source("refs/main", in: repository), limit: 128)
        guard let revision = String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.validRevision(revision) else { throw ImportError.invalidRepository }
        return revision
    }

    private static func validRevision(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func modelFiles(snapshot: String, in repository: URL) throws -> [String: URL] {
        let configName = "config.json"
        let indexName = "model.safetensors.index.json"
        func file(_ name: String) throws -> URL { try source(snapshot + "/" + name, in: repository) }
        let decoder = JSONDecoder()
        let configURL = try file(configName)
        let config = try decoder.decode(Configuration.self, from: smallFile(configURL))
        guard config.modelType == "gpt_oss", config.quantization.mode == "mxfp4", config.quantization.bits == 4
        else { throw ImportError.invalidRepository }
        let indexURL = try file(indexName)
        let index = try decoder.decode(WeightIndex.self, from: smallFile(indexURL))
        guard !index.weights.isEmpty, index.metadata.totalSize > 0 else { throw ImportError.incomplete }
        var files = [configName: configURL, indexName: indexURL]
        var total: Int64 = 0
        for name in Set(index.weights.values) {
            guard name.range(of: #"^model-[0-9]{5}-of-[0-9]{5}\.safetensors$"#, options: .regularExpression) != nil
            else { throw ImportError.incomplete }
            let url = try file(name)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let prefix = try handle.read(upToCount: 8) ?? Data()
            guard prefix.count == 8 else { throw ImportError.incomplete }
            let headerSize = prefix.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
            let length = try handle.seekToEnd()
            guard headerSize > 0, length > 8, headerSize < length - 8,
                  let size = Int64(exactly: length - 8 - headerSize), size <= index.metadata.totalSize - total
            else { throw ImportError.incomplete }
            total += size
            files[name] = url
        }
        guard total == index.metadata.totalSize else { throw ImportError.incomplete }
        for name in ["tokenizer.json", "tokenizer_config.json"] { files[name] = try file(name) }
        for name in ["special_tokens_map.json", "generation_config.json", "chat_template.jinja"]
        where FileManager.default.fileExists(atPath: repository.appendingPathComponent(snapshot + "/" + name).path) {
            files[name] = try file(name)
        }
        return files
    }

    /// Snapshot symlinks may point into the repository's blobs directory, never outside the granted folder.
    private func source(_ path: String, in repository: URL) throws -> URL {
        let file = repository.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(repository.path + "/") else { throw ImportError.invalidRepository }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { throw ImportError.incomplete }
        return file
    }

    private func smallFile(_ url: URL, limit: Int = 8 * 1_024 * 1_024) throws -> Data {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else {
            throw ImportError.invalidRepository
        }
        return try Data(contentsOf: url)
    }

    private func copy(_ source: URL, to destination: URL) throws {
        if clonefile(source.path, destination.path, 0) == 0 { return }
        let cloneError = errno
        guard cloneError == EXDEV || cloneError == ENOTSUP else {
            throw POSIXError(POSIXErrorCode(rawValue: cloneError) ?? .EIO)
        }
        // A non-cloning volume requires a full copy. Propagate disk-full errors and discard the staging files.
        try FileManager.default.copyItem(at: source, to: destination)
    }

    private enum ImportError: LocalizedError {
        case invalidRepository, incomplete
        var errorDescription: String? {
            switch self {
            case .invalidRepository: String(localized: "model.import.invalid_repository",
                                           defaultValue: "Select the GPT-OSS 20B MXFP4-Q8 Hugging Face model folder.")
            case .incomplete: String(
                localized: "model.import.incomplete",
                defaultValue: "The selected model is incomplete. Check the tokenizer and all weight files."
            )
            }
        }
    }
}

private extension MacModelImport {
    // HubClient in the pinned Noctis package resolves models through its own cache.
    // Publish only file links there. Downloads can still write to the app's cache.
    struct LinkRecord: Codable {
        let revision: String
        let previousRevision: String?
        let links: [String: String]
        let displaced: Set<String>
        let backupID: UUID
    }

    func prepare(repository: URL, cache: URL) throws {
        try Task.checkCancellation()
        let repository = repository.resolvingSymlinksInPath().standardizedFileURL
        let target = cache.appendingPathComponent(Self.repositoryName).resolvingSymlinksInPath().standardizedFileURL
        guard repository != target, repository.lastPathComponent == Self.repositoryName else { return }
        let marker = target.appendingPathComponent(".noctis-cli-links.json")
        let previous = (try? smallFile(marker)).flatMap { try? JSONDecoder().decode(LinkRecord.self, from: $0) }
        let current = try? revision(in: target)
        // modelFiles only accepts files owned by this repository (including its internal Hub blob links).
        let appHasModel = current.flatMap { try? modelFiles(snapshot: "snapshots/" + $0, in: target) } != nil
        if appHasModel {
            if let previous {
                try detach(previous, from: target, repository: repository, marker: marker, restoreRef: false)
            }
            return
        }
        let cliRevision = try? revision(in: repository)
        let files = cliRevision.flatMap { try? modelFiles(snapshot: "snapshots/" + $0, in: repository) }
        if let previous {
            if current == cliRevision, previous.revision == current, let files,
               linkedSnapshotMatches(previous, files: files, target: target) { return }
            try detach(previous, from: target, repository: repository, marker: marker)
        }
        guard let cliRevision, let files else { return }
        try attach(files: files, revision: cliRevision, target: target, repository: repository, marker: marker)
    }

    func linkedSnapshotMatches(_ record: LinkRecord, files: [String: URL], target: URL) -> Bool {
        let snapshot = target.appendingPathComponent("snapshots/" + record.revision)
        guard record.links == files.mapValues(\.path) else { return false }
        return record.links.allSatisfy { name, source in
            (try? FileManager.default.destinationOfSymbolicLink(atPath: snapshot.appendingPathComponent(name).path))
                == source
        }
    }

    func existsIncludingBrokenLink(_ file: URL) -> Bool {
        let manager = FileManager.default
        if manager.fileExists(atPath: file.path) { return true }
        return (try? manager.destinationOfSymbolicLink(atPath: file.path)) != nil
    }

    func attach(files: [String: URL], revision: String, target: URL, repository: URL, marker: URL) throws {
        let manager = FileManager.default
        let snapshot = target.appendingPathComponent("snapshots/" + revision)
        let refs = target.appendingPathComponent("refs")
        try manager.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try manager.createDirectory(at: refs, withIntermediateDirectories: true)
        let links = files.mapValues(\.path)
        let displaced = Set(links.keys.filter { existsIncludingBrokenLink(snapshot.appendingPathComponent($0)) })
        let record = LinkRecord(revision: revision, previousRevision: try? self.revision(in: target),
                                links: links, displaced: displaced, backupID: UUID())
        let backup = snapshot.appendingPathComponent(".noctis-cli-" + record.backupID.uuidString)
        try JSONEncoder().encode(record).write(to: marker, options: .atomic)
        do {
            if !displaced.isEmpty { try manager.createDirectory(at: backup, withIntermediateDirectories: false) }
            for (name, source) in links {
                try Task.checkCancellation()
                let file = snapshot.appendingPathComponent(name)
                if displaced.contains(name) { try manager.moveItem(at: file, to: backup.appendingPathComponent(name)) }
                try manager.createSymbolicLink(atPath: file.path,
                                               withDestinationPath: source)
            }
            try revision.write(to: refs.appendingPathComponent("main"), atomically: true, encoding: .utf8)
        } catch {
            try detach(record, from: target, repository: repository, marker: marker)
            throw error
        }
    }

    func detach(_ record: LinkRecord, from target: URL, repository: URL, marker: URL,
                restoreRef: Bool = true) throws {
        let manager = FileManager.default
        guard Self.validRevision(record.revision) else { return }
        let snapshot = target.appendingPathComponent("snapshots/" + record.revision)
        let backup = snapshot.appendingPathComponent(".noctis-cli-" + record.backupID.uuidString)
        for (name, source) in record.links where !name.contains("/") && name != "." && name != ".."
            && source.hasPrefix(repository.path + "/") {
            let file = snapshot.appendingPathComponent(name)
            if (try? manager.destinationOfSymbolicLink(atPath: file.path)) == source {
                try manager.removeItem(at: file)
            }
            let saved = backup.appendingPathComponent(name)
            if record.displaced.contains(name), !existsIncludingBrokenLink(file), existsIncludingBrokenLink(saved) {
                try manager.moveItem(at: saved, to: file)
            }
        }
        if !record.displaced.isEmpty { _ = rmdir(backup.path) } // Preserve any files replaced by another writer.
        if restoreRef, (try? revision(in: target)) == record.revision, record.previousRevision != record.revision {
            let ref = target.appendingPathComponent("refs/main")
            if let previous = record.previousRevision, Self.validRevision(previous) {
                try previous.write(to: ref, atomically: true, encoding: .utf8)
            } else if record.previousRevision == nil {
                try manager.removeItem(at: ref)
            }
        }
        try manager.removeItem(at: marker)
    }
}

private struct Configuration: Decodable {
    let modelType: String
    let quantization: Quantization
    enum CodingKeys: String, CodingKey { case modelType = "model_type", quantization = "quantization_config" }
    struct Quantization: Decodable {
        let mode: String
        let bits: Int
    }
}

private struct WeightIndex: Decodable {
    let weights: [String: String]
    let metadata: WeightMetadata
    enum CodingKeys: String, CodingKey { case weights = "weight_map", metadata }
}

private struct WeightMetadata: Decodable {
    let totalSize: Int64
    enum CodingKeys: String, CodingKey { case totalSize = "total_size" }
}
#endif
