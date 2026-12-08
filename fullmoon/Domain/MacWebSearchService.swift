// Created by Sébastien DAGUIN

#if os(macOS)
import Noctis

/// The bundled Python runtime is needed only when a conversation searches the web.
actor MacWebSearchService: WebSearchService {
    nonisolated let supportsTimeRange = true
    private var runtime: EmbeddedSearXNGService?

    func search(query: String) async throws -> [SearchResult] {
        try await search(query: query, timeRange: nil)
    }

    func search(query: String, timeRange: WebSearchTimeRange?) async throws -> [SearchResult] {
        try await search(query: query, timeRange: timeRange, category: .general)
    }

    func search(
        query: String, timeRange: WebSearchTimeRange?, category: WebSearchCategory
    ) async throws -> [SearchResult] {
        try Task.checkCancellation()
        if runtime == nil { runtime = try EmbeddedSearXNGService.bundled() }
        guard let runtime else { throw EmbeddedSearXNGError.runtimeUnavailable }
        return try await runtime.search(query: query, timeRange: timeRange, category: category)
    }
}
#endif
