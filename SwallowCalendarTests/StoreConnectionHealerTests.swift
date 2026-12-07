//
//  StoreConnectionHealerTests.swift
//  SwallowCalendarTests
//
//  store 连接自愈器测试（fix: todo-completed-blank-until-restart）
//  故障背景：长跑进程 SQLite 连接丢失 schema 视图（no such table）后持续报错，
//  四界面空白直至重启；自愈 = 累计指纹失败达阈值时重建容器并重注入。
//  覆盖：工厂重建数据完好 / 阈值触发 / 成功清零 / 指纹过滤 / in-memory 跳过 / 节流。
//

import XCTest
import SwiftData
import CoreData
@testable import SwallowCalendar

/// 极简探针模型，避免依赖业务模型字段
@Model
final class HealerProbe {
    var createdAt: Date = Date()
    init() {}
}

/// 引用类型计数器（供逃逸闭包累加）
private final class Counter {
    var value = 0
}

@MainActor
final class StoreConnectionHealerTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("healer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeDiskContainer() throws -> ModelContainer {
        let config = ModelConfiguration(url: tempDir.appendingPathComponent("probe.store"))
        return try ModelContainer(for: HealerProbe.self, configurations: config)
    }

    /// 复刻本次故障指纹：SQLite 报 no such table
    private func fingerprintError() -> NSError {
        NSError(
            domain: "NSSQLiteErrorDomain",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "I/O error for database at default.store. SQLite error code:1, 'no such table: ZCACHEDEVENT'"
            ]
        )
    }

    /// 带计数 spy 的 healer（避免触发真实的应用级重注入）
    private func makeSpyHealer(container: ModelContainer) throws -> (StoreConnectionHealer, Counter) {
        let counter = Counter()
        let healer = StoreConnectionHealer()
        healer.configure(with: container)
        healer.rebuildHandler = { counter.value += 1 }
        return (healer, counter)
    }

    /// 工厂按同一存储位置重建容器：原数据可读、可继续写入（自愈不损数据）
    func testFactoryRebuildKeepsDataReadableAndWritable() throws {
        let url = tempDir.appendingPathComponent("probe.store")
        var legacy: ModelContainer? = try ModelContainer(for: HealerProbe.self, configurations: ModelConfiguration(url: url))
        let writer = ModelContext(legacy!)
        writer.insert(HealerProbe())
        try writer.save()
        legacy = nil  // 释放旧容器（关闭旧连接）

        let rebuilt = try ModelContainer(for: HealerProbe.self, configurations: ModelConfiguration(url: url))
        let fresh = ModelContext(rebuilt)
        XCTAssertEqual(try fresh.fetchCount(FetchDescriptor<HealerProbe>()), 1)
        fresh.insert(HealerProbe())
        try fresh.save()
        XCTAssertEqual(try fresh.fetchCount(FetchDescriptor<HealerProbe>()), 2)
    }

    /// 连续达到阈值次 no such table 失败触发重建回调
    func testThresholdFailuresTriggerRebuild() throws {
        let container = try makeDiskContainer()
        let (healer, counter) = try makeSpyHealer(container: container)

        for _ in 0..<StoreConnectionHealer.failureThreshold {
            healer.recordFailure(operation: "测试", underlying: fingerprintError())
        }

        XCTAssertEqual(counter.value, 1)
    }

    /// 成功读取清零计数：3 失败 + 1 成功 + 3 失败不触发
    func testRecordSuccessResetsCounter() throws {
        let container = try makeDiskContainer()
        let (healer, counter) = try makeSpyHealer(container: container)

        for _ in 0..<3 { healer.recordFailure(operation: "测试", underlying: fingerprintError()) }
        healer.recordSuccess()
        for _ in 0..<3 { healer.recordFailure(operation: "测试", underlying: fingerprintError()) }

        XCTAssertEqual(counter.value, 0)
    }

    /// 非 schema 丢失错误不计入计数（指纹过滤）
    func testNonSchemaLossErrorNotCounted() throws {
        let container = try makeDiskContainer()
        let (healer, counter) = try makeSpyHealer(container: container)

        let plain = NSError(domain: NSCocoaErrorDomain, code: 256)
        for _ in 0..<(StoreConnectionHealer.failureThreshold - 1) {
            healer.recordFailure(operation: "测试", underlying: plain)
        }
        healer.recordFailure(operation: "测试", underlying: fingerprintError())

        XCTAssertEqual(counter.value, 0)
    }

    /// in-memory 容器触发时不执行重建（避免另建新文件丢失内存数据）
    func testInMemoryContainerSkipsRebuild() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: HealerProbe.self, configurations: config)
        let context = ModelContext(container)
        context.insert(HealerProbe())
        try context.save()

        let (healer, counter) = try makeSpyHealer(container: container)
        for _ in 0..<StoreConnectionHealer.failureThreshold {
            healer.recordFailure(operation: "测试", underlying: fingerprintError())
        }

        XCTAssertEqual(counter.value, 0)
        // 数据完好
        let fresh = ModelContext(container)
        XCTAssertEqual(try fresh.fetchCount(FetchDescriptor<HealerProbe>()), 1)
    }

    /// 节流窗口内不重复触发（兼防重入）
    func testRebuildThrottledWithinInterval() throws {
        let container = try makeDiskContainer()
        let (healer, counter) = try makeSpyHealer(container: container)

        for _ in 0..<StoreConnectionHealer.failureThreshold {
            healer.recordFailure(operation: "测试", underlying: fingerprintError())
        }
        for _ in 0..<StoreConnectionHealer.failureThreshold {
            healer.recordFailure(operation: "测试", underlying: fingerprintError())
        }

        XCTAssertEqual(counter.value, 1)
    }
}
