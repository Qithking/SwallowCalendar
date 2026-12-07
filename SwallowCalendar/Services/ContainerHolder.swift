//
//  ContainerHolder.swift
//  SwallowCalendar
//
//  应用 ModelContainer 的可观察持有者：连接自愈重建容器后经此发布变更，
//  驱动持有它的根视图重算，使 .modelContainer 环境与 @Query 切换到新容器
//  （服务层数据由各服务 configure 重入恢复）。
//

import SwiftUI
import SwiftData

@MainActor
final class ContainerHolder: ObservableObject {
    static let shared = ContainerHolder()

    @Published private(set) var container: ModelContainer?

    private init() {}

    func set(_ container: ModelContainer) {
        self.container = container
    }
}
