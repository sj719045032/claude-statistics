import Foundation
import XCTest
import ClaudeStatisticsKit

@testable import Claude_Statistics

final class SessionHierarchyTests: XCTestCase {
    func testFamiliesFoldNestedAgentsIntoRoot() throws {
        let root = makeSession(id: "root", modified: 10)
        let child = makeSession(id: "child", modified: 30, parentID: "root", depth: 1, path: "/root/review")
        let grandchild = makeSession(id: "grandchild", modified: 20, parentID: "child", depth: 2, path: "/root/review/tests")
        let standalone = makeSession(id: "standalone", modified: 15)

        let families = SessionHierarchy.families(from: [root, child, grandchild, standalone])

        XCTAssertEqual(families.map(\.root.id), ["root", "standalone"])
        let rootFamily = try XCTUnwrap(families.first)
        XCTAssertEqual(rootFamily.descendants.map(\.id), ["child", "grandchild"])
        XCTAssertEqual(rootFamily.sessionIDs, ["root", "child", "grandchild"])
        XCTAssertEqual(rootFamily.latestModified, child.lastModified)
        XCTAssertEqual(child.agentDisplayName, "review")
        XCTAssertFalse(root.isSubagentSession)
        XCTAssertTrue(child.isSubagentSession)
    }

    func testOrphanAgentRemainsVisibleAsItsOwnFamily() throws {
        let orphan = makeSession(id: "orphan", modified: 10, parentID: "missing", depth: 1)

        let family = try XCTUnwrap(SessionHierarchy.families(from: [orphan]).first)

        XCTAssertEqual(family.root.id, "orphan")
        XCTAssertTrue(family.descendants.isEmpty)
    }

    func testSearchResultsIncludeAvailableAncestors() {
        let root = makeSession(id: "root", modified: 10)
        let child = makeSession(id: "child", modified: 20, parentID: "root", depth: 1)
        let grandchild = makeSession(id: "grandchild", modified: 30, parentID: "child", depth: 2)

        let included = SessionHierarchy.includingAncestors(
            of: [grandchild],
            from: [root, child, grandchild]
        )

        XCTAssertEqual(Set(included.map(\.id)), ["root", "child", "grandchild"])
    }

    func testAggregateMetricsUseFullStatsOrQuickStatsOncePerSession() throws {
        let root = makeSession(id: "root", modified: 10)
        let child = makeSession(id: "child", modified: 20, parentID: "root", depth: 1)
        let quickStats = [
            root.id: SessionQuickStats(messageCount: 4, totalTokens: 1_000, estimatedCost: 1.25),
            child.id: SessionQuickStats(messageCount: 6, totalTokens: 2_000, estimatedCost: 2.75),
        ]

        let metrics = try XCTUnwrap(SessionListMetrics.aggregate(
            sessions: [root, child],
            parsedStats: [:],
            quickStats: quickStats
        ))

        XCTAssertEqual(metrics.messageCount, 10)
        XCTAssertEqual(metrics.totalTokens, 3_000)
        XCTAssertEqual(metrics.estimatedCost, 4.0, accuracy: 0.0001)
    }

    func testAggregateStatsMergesSubagentModelsAndToolsWhilePreservingRootContext() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_300)
        let child = makeSession(id: "child", modified: 20, parentID: "root", depth: 1)

        var rootStats = SessionStats()
        rootStats.model = "gemini-4-neon-high"
        rootStats.contextTokens = 500_000
        rootStats.userMessageCount = 2
        rootStats.assistantMessageCount = 3
        rootStats.fiveMinSlices[t1] = DaySlice(
            totalInputTokens: 1_000_000,
            totalOutputTokens: 100_000,
            cacheReadTokens: 2_000_000,
            messageCount: 5,
            toolUseCounts: ["Read": 4],
            modelBreakdown: [
                "gemini-4-neon-high": ModelTokenStats(inputTokens: 1_000_000, outputTokens: 100_000, cacheReadTokens: 2_000_000, messageCount: 3)
            ]
        )
        rootStats.precomputeAggregates()

        var childStats = SessionStats()
        childStats.model = "gemini-4-neon-high"
        childStats.contextTokens = 50_000
        childStats.userMessageCount = 1
        childStats.assistantMessageCount = 4
        childStats.fiveMinSlices[t2] = DaySlice(
            totalInputTokens: 500_000,
            totalOutputTokens: 200_000,
            cacheReadTokens: 1_000_000,
            messageCount: 5,
            toolUseCounts: ["Read": 2, "Bash": 3],
            modelBreakdown: [
                "gemini-4-neon-high": ModelTokenStats(inputTokens: 500_000, outputTokens: 200_000, cacheReadTokens: 1_000_000, messageCount: 4)
            ]
        )
        childStats.precomputeAggregates()

        let merged = SessionHierarchy.aggregateStats(
            rootStats: rootStats,
            subagents: [child],
            subagentStats: [child.id: childStats]
        )

        XCTAssertEqual(merged.model, "gemini-4-neon-high")
        XCTAssertEqual(merged.contextTokens, 500_000)
        XCTAssertEqual(merged.contextWindowSize, 1_000_000)
        XCTAssertEqual(merged.contextUsagePercent, 50)
        XCTAssertEqual(merged.totalInputTokens, 1_500_000)
        XCTAssertEqual(merged.totalOutputTokens, 300_000)
        XCTAssertEqual(merged.cacheReadTokens, 3_000_000)
        XCTAssertEqual(merged.totalTokens, 4_800_000)
        XCTAssertEqual(merged.modelBreakdown["gemini-4-neon-high"]?.messageCount, 7)
        XCTAssertEqual(merged.toolUseCounts["Read"], 6)
        XCTAssertEqual(merged.toolUseCounts["Bash"], 3)
        XCTAssertEqual(merged.estimatedCost, rootStats.estimatedCost + childStats.estimatedCost, accuracy: 0.0001)
    }

    func testMergeTrendPointsSumsMatchingTimestampsInOrder() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_003_600)
        let merged = SessionHierarchy.mergeTrendPoints([
            [TrendDataPoint(time: t2, tokens: 300, cost: 0.3), TrendDataPoint(time: t1, tokens: 100, cost: 0.1)],
            [TrendDataPoint(time: t1, tokens: 200, cost: 0.25)],
        ])

        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].time, t1)
        XCTAssertEqual(merged[0].tokens, 300)
        XCTAssertEqual(merged[0].cost, 0.35, accuracy: 0.0001)
        XCTAssertEqual(merged[1].time, t2)
        XCTAssertEqual(merged[1].tokens, 300)
        XCTAssertEqual(merged[1].cost, 0.3, accuracy: 0.0001)
    }

    private func makeSession(
        id: String,
        modified: TimeInterval,
        parentID: String? = nil,
        depth: Int? = nil,
        path: String? = nil
    ) -> Session {
        var metadata: [String: String] = [:]
        if let parentID {
            metadata[SessionRelationshipMetadataKey.parentSessionID] = parentID
        }
        if let depth {
            metadata[SessionRelationshipMetadataKey.agentDepth] = String(depth)
        }
        if let path {
            metadata[SessionRelationshipMetadataKey.agentPath] = path
        }
        return Session(
            id: id,
            externalID: id,
            provider: "test",
            projectPath: "/tmp/project",
            filePath: "/tmp/\(id).jsonl",
            startTime: nil,
            lastModified: Date(timeIntervalSince1970: modified),
            fileSize: 1,
            metadata: metadata
        )
    }
}
