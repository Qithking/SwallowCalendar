//
//  StoreConnectionHealer.swift
//  SwallowCalendar
//
//  store 连接自愈：长跑进程的 SQLite 连接在系统电源状态切换等场景下可能丢失
//  schema 视图（每次查询报 no such table，持续到进程结束，重启才恢复）。
//  SQLite 对活连接无修复 API；SwiftData 在 macOS 14 部署目标下也未暴露
//  NSPersistentContainer/coordinator，无法单独重开连接。
//  唯一可行治法 = 按同一 schema/存储位置重建 ModelContainer 并重注入服务层
//  与视图环境，数据在磁盘上完好，新容器打开后立即恢复。
//  2026-12-07 故障实证：唤醒后电源状态波动窗口内连接丢 schema 视图，
//  四界面空白 65 分钟直至手动重启。
//
//  线程模型：被 CacheFetch.perform 从任意线程同步调用（非隔离），
//  全部状态经 NSLock 保护；重建动作内部自行 hop 主线程。
//

import Foundation
import SwiftData
import os

/// store 连接自愈器：检测 schema 丢失指纹（no such table）并自动重建容器
final class StoreConnectionHealer {
    static let shared = StoreConnectionHealer()

    /// 触发重建的连续失败阈值：一轮分钟同步内含 5 处统一读路径，命中即当轮触发
    static let failureThreshold = 5

    /// 两次重建之间的最小间隔，兼防重入：重建期间及失败后 30 秒内不再触发，
    /// 等待分钟级定时器下一轮失败自然重试
    static let minRebuildInterval: TimeInterval = 30

    private let lock = NSLock()
    private var consecutiveFailures = 0
    private var lastRebuildTime: Date?
    private weak var container: ModelContainer?
    /// in-memory 容器（测试/无磁盘文件）重建会另建新文件，触发时跳过
    private var isInMemory = false
    private var handler: () -> Void = {
        StoreConnectionHealer.rebuildApplicationContainers()
    }

    /// 重建动作（默认重注入应用各服务与视图环境；测试可替换为 spy 计数）
    var rebuildHandler: () -> Void {
        get { lock.lock(); defer { lock.unlock() }; return handler }
        set { lock.lock(); defer { lock.unlock() }; handler = newValue }
    }

    init() {}

    /// 注入应用容器
    func configure(with container: ModelContainer) {
        lock.lock()
        defer { lock.unlock() }
        self.container = container
        self.isInMemory = container.configurations.contains { $0.isStoredInMemoryOnly }
    }

    /// 查询成功时清零计数
    func recordSuccess() {
        lock.lock()
        consecutiveFailures = 0
        lock.unlock()
    }

    /// 查询失败时按指纹累计计数，达到阈值即触发容器重建
    func recordFailure(operation: String, underlying: Error) {
        guard Self.isSchemaLossError(underlying) else { return }

        lock.lock()
        consecutiveFailures += 1
        guard consecutiveFailures >= Self.failureThreshold else {
            lock.unlock()
            return
        }
        consecutiveFailures = 0
        if let last = lastRebuildTime, Date().timeIntervalSince(last) < Self.minRebuildInterval {
            lock.unlock()
            return
        }
        lastRebuildTime = Date()
        let shouldRebuild = container != nil && !isInMemory
        let action = handler
        lock.unlock()

        guard shouldRebuild else { return }
        action()
    }

    /// 沿底层错误链查找 SQLite「no such table」指纹（连接丢失 schema 视图的确切特征）
    static func isSchemaLossError(_ error: Error) -> Bool {
        var current: Error? = error
        var depth = 0
        while let err = current, depth < 5 {
            if String(describing: err).contains("no such table") { return true }
            current = (err as NSError).userInfo[NSUnderlyingErrorKey] as? Error
            depth += 1
        }
        return false
    }

    /// 应用级容器重建与重注入：旧连接随旧容器引用释放关闭，
    /// 新容器打开同一 store 文件后服务层与视图环境全部恢复。
    static func rebuildApplicationContainers() {
        Task { @MainActor in
            do {
                // 新容器打开同一 store 文件（WAL 允许与旧连接短暂并存，旧容器随引用释放关闭）
                let newContainer = try ModelContainerFactory.make()

                AppDelegate.sharedModelContainer = newContainer

                EventCacheService.shared.configure(with: newContainer)
                // setMainContext 覆盖旧环境 context（含幂等的存量中文循环键迁移）
                EventCacheService.shared.setMainContext(newContainer.mainContext)

                BackgroundSyncService.shared.configure(with: newContainer)
                DesktopTodoPanelManager.shared.configure(with: newContainer)

                // 发布容器变更：根视图重算，.modelContainer 环境与 @Query 切到新容器
                ContainerHolder.shared.set(newContainer)

                // 自愈器改指向新容器（旧容器引用随重注入全部释放）
                shared.configure(with: newContainer)

                AppLogger.cache.error(
                    "store 连接丢失 schema 视图（no such table），已自动重建容器自愈，数据未受影响"
                )
            } catch {
                AppLogger.cache.error(
                    "store 容器重建失败，等待下次失败再触发: \(String(describing: error), privacy: .public)"
                )
            }
        }
    }
}
