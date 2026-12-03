// Created by Sébastien DAGUIN
import Foundation

@main
struct MacModelImportTests {
    static func main() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let source = temporary.appendingPathComponent(MacModelImport.repositoryName)
        let revision = String(repeating: "1", count: 40)
        let snapshot = source.appendingPathComponent("snapshots/" + revision)
        let refs = source.appendingPathComponent("refs")
        let blobs = source.appendingPathComponent("blobs")
        let cache = temporary.appendingPathComponent("cache")
        let manager = FileManager.default
        for directory in [snapshot, refs, blobs] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data(revision.utf8).write(to: refs.appendingPathComponent("main"))
        let config = #"{"model_type":"gpt_oss","quantization_config":{"mode":"mxfp4","bits":4}}"#
        try Data(config.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        let shardName = "model-00001-of-00001.safetensors"
        let index = #"{"metadata":{"total_size":4},"weight_map":{"layer":"model-00001-of-00001.safetensors"}}"#
        try Data(index.utf8).write(to: snapshot.appendingPathComponent("model.safetensors.index.json"))
        for name in ["tokenizer.json", "tokenizer_config.json"] {
            try Data("{}".utf8).write(to: snapshot.appendingPathComponent(name))
        }
        let blob = blobs.appendingPathComponent("weight")
        let contents = Data([2, 0, 0, 0, 0, 0, 0, 0, 123, 125, 1, 2, 3, 4])
        try contents.write(to: blob)
        let shard = snapshot.appendingPathComponent(shardName)
        try manager.createSymbolicLink(atPath: shard.path, withDestinationPath: "../../blobs/weight")

        try await automaticReuse(source: source, cache: temporary.appendingPathComponent("auto"), revision: revision,
                                 shardName: shardName, blob: blob)
        try await MacModelImport.install(from: source, into: cache)
        let installed = cache.appendingPathComponent(MacModelImport.repositoryName)
        let installedShard = installed.appendingPathComponent("snapshots/" + revision + "/" + shardName)
        let targetRef = installed.appendingPathComponent("refs/main")
        let storedRevision = try String(contentsOf: targetRef, encoding: .utf8)
        let copied = try Data(contentsOf: installedShard)
        precondition(storedRevision == revision && copied == contents)
        let extra = installedShard.deletingLastPathComponent().appendingPathComponent("README.md")
        try Data("keep".utf8).write(to: extra)
        try manager.removeItem(at: installedShard)
        try await MacModelImport.install(from: source, into: cache)
        precondition((try? Data(contentsOf: extra)) == Data("keep".utf8))
        precondition((try? Data(contentsOf: installedShard)) == contents)
        try Data(contents.dropLast()).write(to: blob)
        try await expectFailure { try await MacModelImport.install(from: source, into: cache) }
        precondition((try? Data(contentsOf: installedShard)) == contents)

        try manager.removeItem(at: shard)
        try manager.createSymbolicLink(at: shard, withDestinationURL: installedShard)
        try await expectFailure { try await MacModelImport.install(from: source, into: cache) }
        try Data("../123".utf8).write(to: refs.appendingPathComponent("main"))
        try await expectFailure { try await MacModelImport.install(from: source, into: cache) }
        if let argument = CommandLine.arguments.dropFirst().first {
            let actual = URL(fileURLWithPath: argument)
            let testCache = temporary.appendingPathComponent("real-auto")
            try await MacModelImport.prepareForLoading(from: actual, into: testCache)
            let current = try String(contentsOf: actual.appendingPathComponent("refs/main"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let directory = "snapshots/" + current
            let original = actual.appendingPathComponent(directory)
            let projected = testCache.appendingPathComponent(MacModelImport.repositoryName + "/" + directory)
            let weights = try manager.contentsOfDirectory(atPath: original.path).filter { $0.hasSuffix(".safetensors") }
            precondition(!weights.isEmpty)
            for name in weights {
                let from = original.appendingPathComponent(name).resolvingSymlinksInPath()
                let to = projected.appendingPathComponent(name).resolvingSymlinksInPath()
                precondition(from.standardizedFileURL == to.standardizedFileURL)
            }
            print("All local Hub weight shards opened directly from the CLI repository")
        }
        print("Mac model import, incomplete weights, symlink boundaries and revision checks passed")
    }

    static func automaticReuse(source: URL, cache: URL, revision: String, shardName: String, blob: URL) async throws {
        let manager = FileManager.default
        let absent = source.deletingLastPathComponent().appendingPathComponent("absent/" + MacModelImport.repositoryName)
        try await MacModelImport.prepareForLoading(from: absent, into: cache)
        precondition(!manager.fileExists(atPath: cache.path))
        let cliRef = source.appendingPathComponent("refs/main")
        let repository = cache.appendingPathComponent(MacModelImport.repositoryName)
        let ref = repository.appendingPathComponent("refs/main")
        let snapshot = repository.appendingPathComponent("snapshots/" + revision)
        let shard = snapshot.appendingPathComponent(shardName)
        let auxiliary = snapshot.appendingPathComponent("README.md")
        let oldRevision = String(repeating: "2", count: 40)
        try manager.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try manager.createDirectory(at: ref.deletingLastPathComponent(), withIntermediateDirectories: true)
        try oldRevision.write(to: ref, atomically: true, encoding: .utf8)
        try manager.createSymbolicLink(atPath: shard.path, withDestinationPath: "../../blobs/interrupted")
        try Data("keep".utf8).write(to: auxiliary)

        try await MacModelImport.prepareForLoading(from: source, into: cache)
        let actual = try manager.destinationOfSymbolicLink(atPath: shard.path)
        precondition(URL(fileURLWithPath: actual).standardizedFileURL == blob.resolvingSymlinksInPath().standardizedFileURL)
        let inode = try manager.attributesOfItem(atPath: shard.path)[.systemFileNumber] as? NSNumber
        try await MacModelImport.prepareForLoading(from: source, into: cache)
        precondition(inode != nil && (try? manager.attributesOfItem(atPath: shard.path)[.systemFileNumber] as? NSNumber) == inode)

        let next = String(repeating: "3", count: 40)
        let nextSource = source.appendingPathComponent("snapshots/" + next)
        try manager.copyItem(at: source.appendingPathComponent("snapshots/" + revision), to: nextSource)
        try next.write(to: cliRef, atomically: true, encoding: .utf8)
        try await MacModelImport.prepareForLoading(from: source, into: cache)
        precondition((try? String(contentsOf: ref, encoding: .utf8)) == next)
        precondition((try? manager.destinationOfSymbolicLink(atPath: shard.path)) == "../../blobs/interrupted")
        precondition((try? Data(contentsOf: auxiliary)) == Data("keep".utf8))
        try manager.removeItem(at: nextSource.appendingPathComponent("tokenizer.json"))
        try await MacModelImport.prepareForLoading(from: source, into: cache)
        precondition((try? String(contentsOf: ref, encoding: .utf8)) == oldRevision)
        let detached = repository.appendingPathComponent("snapshots/" + next + "/" + shardName)
        precondition((try? manager.destinationOfSymbolicLink(atPath: detached.path)) == nil)

        try revision.write(to: cliRef, atomically: true, encoding: .utf8)
        try await MacModelImport.prepareForLoading(from: source, into: cache)
        try await MacModelImport.install(from: source, into: cache)
        try await MacModelImport.prepareForLoading(from: source, into: cache)
        precondition((try? String(contentsOf: ref, encoding: .utf8)) == revision)
        precondition((try? manager.destinationOfSymbolicLink(atPath: shard.path)) == nil)
        precondition((try? Data(contentsOf: shard)) == (try? Data(contentsOf: blob)))
        print("Automatic cache reuse, repeat launches, revision changes, app cache priority and fallback passed")
    }

    private static func expectFailure(_ work: @Sendable () async throws -> Void) async throws {
        do { try await work() } catch { return }
        preconditionFailure("An invalid repository was accepted")
    }
}
