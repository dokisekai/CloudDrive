//
//  VaultListView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  保险库卡片列表/网格视图 (支持自适应流式网格排版)
//

import SwiftUI
import AppKit
import CloudDriveCore

struct VaultListView: View {
    let vaults: [VaultInfo]
    @ObservedObject var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared
    let onRequestDelete: (VaultInfo) -> Void
    var onEdit: ((VaultInfo) -> Void)? = nil
    var onChangePassword: ((VaultInfo) -> Void)? = nil
    var onOpenFileBrowser: ((VaultInfo) -> Void)? = nil
    var onViewTransfers: ((VaultInfo) -> Void)? = nil
    var onConsistencyCheck: ((VaultInfo) -> Void)? = nil
    
    // 紧凑自适应网格布局：控制卡片尺寸，一排可展示更多加密库
    private let columns = [
        GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 16)
    ]
    
    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(vaults) { vault in
                    VaultCardView(
                        vaultId: vault.id,
                        appState: appState,
                        onRequestDelete: { onRequestDelete(vault) },
                        onEdit: { v in onEdit?(v) },
                        onChangePassword: { v in onChangePassword?(v) },
                        onOpenFileBrowser: { v in onOpenFileBrowser?(v) },
                        onViewTransfers: { v in onViewTransfers?(v) },
                        onConsistencyCheck: { v in onConsistencyCheck?(v) }
                    )
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .background(CDColor.Surface.canvas)
    }
}
