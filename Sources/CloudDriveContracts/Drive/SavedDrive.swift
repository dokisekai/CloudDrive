//
//  SavedDrive.swift
//  CloudDriveContracts
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  网盘连接实体：网盘（连接）与加密库（挂载在网盘上）分离。
//  网盘只连接一次，加密库创建时从已连接网盘中选择。
//

import Foundation

public struct SavedDrive: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var storageType: StorageType
    /// 不含密钥的连接配置（密钥存钥匙串，按 drive id 关联）
    public var config: StorageConfiguration
    public var createdAt: Date

    public init(id: String, name: String, storageType: StorageType, config: StorageConfiguration, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.storageType = storageType
        self.config = config
        self.createdAt = createdAt
    }

    /// 去重判定用的连接身份标识
    public var identity: String { config.connectionIdentity }

    /// 简短连接摘要（地址/账号），供列表副标题显示
    public var summary: String {
        switch config {
        case .webdav(let c): return "\(c.baseURL) · \(c.username)"
        case .baidupan(let c): return "我的应用数据/\(c.appFolderName)"
        case .s3(let c): return "\(c.endpoint) · \(c.bucket)"
        case .smb(let c): return "\(c.host)/\(c.share)"
        case .ftp(let c): return c.host
        case .nfs(let c): return "\(c.host):\(c.export)"
        case .pan123: return "123云盘"
        case .local: return "本地文件夹"
        }
    }
}
