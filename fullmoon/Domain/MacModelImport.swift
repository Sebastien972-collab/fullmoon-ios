// Created by Sébastien DAGUIN

#if os(macOS)
import Darwin
import Foundation
#if canImport(HuggingFace)
import HuggingFace
#endif

/// Reads only the revision selected by the local Hub repository's refs/main.
actor MacModelImport {
    static let repositoryName = "models--mlx-community--gpt-oss-20b-MXFP4-Q8"
    private static let worker = MacModelImport()

    static var suggestedRepositoryURL: URL {
        let home = FileManager.default.homeDirectory(forUser: NSUserName()) ?? URL.homeDirectory
        return home.appendingPathComponent(".cache/huggingface/hub").appendingPathComponent(repositoryName)
    }

    #if canImport(HuggingFace)
    static func install(from repository: URL) async throws {
        try await install(from: repository, into: HubCache.default.cacheDirectory)
    }
    #endif

    static func install(from repository: URL, into cache: URL) async throws {
        try await worker.install(repository, cache: cache)
    }

    private func install(_ selectedURL: URL, cache: URL) throws {
        let repository = selectedURL.resolvingSymlinksInPath().standardizedFileURL
        guard repository.lastPathComponent == Self.repositoryName else { throw ImportError.invalidRepository }
        let revisionURL = try source("refs/main", in: repository)
        guard let ref = try String(bytes: smallFile(revisionURL, limit: 128), encoding: .utf8) else {
            throw ImportError.invalidRepository
        }
        let revision = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard revision.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil else {
            throw ImportError.invalidRepository
        }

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
