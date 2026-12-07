//
//  ModelContainerFactory.swift
//  SwallowCalendar
//
//  应用 store 容器工厂：启动创建与连接自愈重建共用，
//  保证重建容器与原容器 schema 一致、存储位置一致。
//

import Foundation
import SwiftData

enum ModelContainerFactory {
    /// 创建应用 ModelContainer。
    /// - Parameter url: 指定存储位置（测试用临时目录）；nil 时用 SwiftData 默认位置（default.store）
    static func make(url: URL? = nil) throws -> ModelContainer {
        let schema = Schema([
            CalendarPreference.self,
            CustomCalendarSource.self,
            CachedEvent.self,
        ])
        let configuration = url.map { ModelConfiguration(schema: schema, url: $0) }
            ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}
