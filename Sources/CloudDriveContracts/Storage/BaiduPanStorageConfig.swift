//
//  BaiduPanStorageConfig.swift
//  CloudDriveContracts
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//

import Foundation

public struct BaiduPanStorageConfig: Codable, Hashable, Sendable {
    /// 客户端不再内置 AppKey / ClientSecret；请通过独立鉴权服务（authServiceURL）完成授权与令牌轮换，
    /// 或在「直连百度开放平台」模式下自行填写个人开发者凭证。
    public static let builtInAppID = "25242870"
    public static let builtInAppKey = ""
    public static let builtInClientSecret = ""
    public static let builtInAppFolderName = "javatest"
    public static var defaultAuthServiceURL: String {
        let override = ProcessInfo.processInfo.environment["CLOUDDRIVE_BAIDU_AUTH_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return override.isEmpty ? "https://baidu-auth.example.invalid" : override
    }

    /// 校验鉴权服务基地址：公网地址强制使用 HTTPS，仅本机回环地址（127.0.0.1 / localhost / ::1）允许 HTTP。
    /// 同时拒绝内嵌账号密码或 query/fragment，防止令牌被明文传输或误拼路径。
    public static func validatedAuthServiceBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let url = components.url else {
            return nil
        }
        if scheme == "http" {
            let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
            guard loopbackHosts.contains(host) else { return nil }
        }
        return url
    }

    // 旧版内置应用没有服务地址。个人应用、显式直连和自定义服务保持原路由。
    private static func resolveService(_ url: String?, appID: String, appKey: String, secret: String) -> String {
        let address = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard address.isEmpty, appKey.isEmpty, secret.isEmpty,
              appID.isEmpty || appID == builtInAppID else { return address }
        return defaultAuthServiceURL
    }

    public var appID: String
    public var appKey: String
    public var clientSecret: String
    public var authServiceURL: String
    public var appFolderName: String
    public var rootPath: String
    public var refreshToken: String
    public var accessToken: String
    public var expiresAt: Date?
    public var maxRequestsPerMinute: Int
    public var maxRequestsPerDay: Int

    public var usesAuthService: Bool {
        !authServiceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(
        appID: String = builtInAppID,
        appKey: String = builtInAppKey,
        clientSecret: String = builtInClientSecret,
        authServiceURL: String? = nil,
        appFolderName: String = builtInAppFolderName,
        rootPath: String = "/",
        refreshToken: String = "",
        accessToken: String = "",
        expiresAt: Date? = nil,
        maxRequestsPerMinute: Int = 600,
        maxRequestsPerDay: Int = 50_000
    ) {
        self.appID = appID
        self.appKey = appKey
        self.clientSecret = clientSecret
        self.authServiceURL = Self.resolveService(authServiceURL, appID: appID, appKey: appKey, secret: clientSecret)
        self.appFolderName = appFolderName
        self.rootPath = rootPath
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.maxRequestsPerMinute = maxRequestsPerMinute
        self.maxRequestsPerDay = maxRequestsPerDay
    }

    private enum CodingKeys: String, CodingKey {
        case appID, appKey, clientSecret, authServiceURL, appFolderName, rootPath, refreshToken, accessToken, expiresAt, maxRequestsPerMinute, maxRequestsPerDay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.appID = try container.decodeIfPresent(String.self, forKey: .appID) ?? ""
        self.appKey = try container.decodeIfPresent(String.self, forKey: .appKey) ?? ""
        self.clientSecret = try container.decodeIfPresent(String.self, forKey: .clientSecret) ?? ""
        self.authServiceURL = Self.resolveService(
            try container.decodeIfPresent(String.self, forKey: .authServiceURL),
            appID: appID, appKey: appKey, secret: clientSecret
        )
        self.appFolderName = try container.decodeIfPresent(String.self, forKey: .appFolderName) ?? Self.builtInAppFolderName
        self.rootPath = try container.decodeIfPresent(String.self, forKey: .rootPath) ?? "/"
        self.refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken) ?? ""
        self.accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken) ?? ""
        self.expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
        self.maxRequestsPerMinute = try container.decodeIfPresent(Int.self, forKey: .maxRequestsPerMinute) ?? 600
        self.maxRequestsPerDay = try container.decodeIfPresent(Int.self, forKey: .maxRequestsPerDay) ?? 50_000
    }
}
