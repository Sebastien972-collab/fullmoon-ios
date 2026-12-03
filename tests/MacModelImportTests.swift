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
            try await MacModelImport.install(from: actual, into: cache)
            print("Local Hub model imported using the current repository snapshot")
        }
        print("Mac model import, incomplete weights, symlink boundaries and revision checks passed")
    }

    private static func expectFailure(_ work: @Sendable () async throws -> Void) async throws {
        do { try await work() } catch { return }
        preconditionFailure("An invalid repository was accepted")
    }
}
