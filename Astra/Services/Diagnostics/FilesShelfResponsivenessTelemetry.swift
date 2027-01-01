import Foundation
import ASTRACore

/// How long the file tree and the documents of a workspace take to read. Paths,
/// names, and document contents are never recorded.
@MainActor
enum FilesShelfResponsivenessTelemetry {
    static func logIndexScan(
        durationMilliseconds: Double,
        fileScope: String,
        rootCount: Int,
        nodeCount: Int,
        errorCount: Int,
        isTruncated: Bool,
        reason: String
    ) {
        PerformanceTelemetry.log(
            "files_shelf_index_scan",
            durationMilliseconds: durationMilliseconds,
            level: durationMilliseconds >= 1_000 ? .warning : .info,
            fields: [
                "scope": fileScope,
                "reason": reason,
                "root_count": PerformanceTelemetryFields.count(rootCount),
                "root_count_bucket": PerformanceTelemetryFields.countBucket(rootCount),
                "node_count": PerformanceTelemetryFields.count(nodeCount),
                "node_count_bucket": PerformanceTelemetryFields.countBucket(nodeCount),
                "error_count": PerformanceTelemetryFields.count(errorCount),
                "truncated": PerformanceTelemetryFields.bool(isTruncated)
            ]
        )
    }

    static func logPreviewLoad(
        durationMilliseconds: Double,
        kind: ShelfTextDocumentKind,
        byteCount: Int64,
        outcome: String
    ) {
        PerformanceTelemetry.log(
            "files_shelf_preview_load",
            durationMilliseconds: durationMilliseconds,
            level: durationMilliseconds >= 750 ? .warning : .info,
            fields: [
                "kind": kind.rawValue,
                "byte_bucket": PerformanceTelemetryFields.byteBucket(Int(clamping: byteCount)),
                "outcome": outcome
            ]
        )
    }
}
