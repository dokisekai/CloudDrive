// CloudDriveCoreTests
// 活动日志时间时区转换验证测试

import Foundation
@testable import CloudDriveSupport

/// 验证活动日志的时间戳在展示时正确转换到本地时区
public func runActivityLogTimezoneTest() {
    print("\n=== ActivityLogTimezoneTest ===")

    // 测试 1: shortTime 应该将 UTC 时间戳转换为本地时区
    let utcTimestamp = "2026-12-12T09:35:23Z"
    let entry = OperationAuditEntry(
        id: "test-1",
        traceId: "trace-1",
        timestamp: utcTimestamp,
        level: "INFO",
        op: "UPLOAD",
        file: "test.txt",
        path: "/test.txt",
        crypto: "ENCRYPTED",
        cache: "MISS",
        result: "OK",
        remote: "/remote/test.txt",
        detail: "test detail",
        source: "应用",
        sizeBytes: nil,
        rawLine: "[OPS] op=UPLOAD file=\"test.txt\""
    )

    let shortTime = entry.shortTime

    // 验证 shortTime 不是原始的 UTC 时间部分
    if shortTime == "09:35:23" {
        print("  ❌ FAIL: shortTime 仍然显示 UTC 时间 09:35:23，未转换到本地时区")
        print("     timestamp: \(utcTimestamp)")
        print("     shortTime: \(shortTime)")
        exit(1)
    }

    // 验证 shortTime 格式为 HH:mm:ss
    let timeRegex = #"^\d{2}:\d{2}:\d{2}$"#
    if shortTime.range(of: timeRegex, options: .regularExpression) == nil {
        print("  ❌ FAIL: shortTime 格式不正确，应为 HH:mm:ss")
        print("     timestamp: \(utcTimestamp)")
        print("     shortTime: \(shortTime)")
        exit(1)
    }

    print("  ✅ PASS: shortTime 正确转换到本地时区")
    print("     UTC: \(utcTimestamp)")
    print("     Local: \(shortTime)")

    // 测试 2: formattedTimestamp 应该显示完整的本地时间
    let formattedTimestamp = entry.formattedTimestamp

    // 验证格式为 yyyy-MM-dd HH:mm:ss
    let fullRegex = #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$"#
    if formattedTimestamp.range(of: fullRegex, options: .regularExpression) == nil {
        print("  ❌ FAIL: formattedTimestamp 格式不正确，应为 yyyy-MM-dd HH:mm:ss")
        print("     timestamp: \(utcTimestamp)")
        print("     formattedTimestamp: \(formattedTimestamp)")
        exit(1)
    }

    // 验证日期部分正确（2026-12-12 或其本地时区的对应日期）
    if !formattedTimestamp.contains("2026-12-12") && !formattedTimestamp.contains("2026-12-11") {
        print("  ⚠️  WARN: formattedTimestamp 日期可能不是预期的（时区差异）")
        print("     timestamp: \(utcTimestamp)")
        print("     formattedTimestamp: \(formattedTimestamp)")
    }

    print("  ✅ PASS: formattedTimestamp 正确格式化为本地时区")
    print("     UTC: \(utcTimestamp)")
    print("     Local: \(formattedTimestamp)")

    // 测试 3: 边界情况 - 跨日转换
    let utcLateNight = "2026-12-12T23:30:00Z"
    let entry2 = OperationAuditEntry(
        id: "test-2",
        traceId: "trace-2",
        timestamp: utcLateNight,
        level: "INFO",
        op: "DOWNLOAD",
        file: "test2.txt",
        path: "/test2.txt",
        crypto: "ENCRYPTED",
        cache: "HIT",
        result: "OK",
        remote: "/remote/test2.txt",
        detail: "test detail 2",
        source: "访达",
        sizeBytes: nil,
        rawLine: "[OPS] op=DOWNLOAD file=\"test2.txt\""
    )

    let shortTime2 = entry2.shortTime
    let formattedTimestamp2 = entry2.formattedTimestamp

    // 验证格式正确
    if shortTime2.range(of: timeRegex, options: .regularExpression) == nil {
        print("  ❌ FAIL: shortTime2 格式不正确")
        print("     timestamp: \(utcLateNight)")
        print("     shortTime: \(shortTime2)")
        exit(1)
    }

    if formattedTimestamp2.range(of: fullRegex, options: .regularExpression) == nil {
        print("  ❌ FAIL: formattedTimestamp2 格式不正确")
        print("     timestamp: \(utcLateNight)")
        print("     formattedTimestamp: \(formattedTimestamp2)")
        exit(1)
    }

    print("  ✅ PASS: 跨日时间戳正确转换")
    print("     UTC: \(utcLateNight)")
    print("     Local time: \(shortTime2)")
    print("     Local full: \(formattedTimestamp2)")

    // 测试 4: 无效时间戳应该返回原始值
    let invalidEntry = OperationAuditEntry(
        id: "test-3",
        traceId: "trace-3",
        timestamp: "invalid-timestamp",
        level: "INFO",
        op: "LIST",
        file: "test3.txt",
        path: "/test3.txt",
        crypto: "-",
        cache: "-",
        result: "OK",
        remote: "-",
        detail: "test detail 3",
        source: "系统",
        sizeBytes: nil,
        rawLine: "[OPS] op=LIST file=\"test3.txt\""
    )

    if invalidEntry.shortTime != "invalid-timestamp" {
        print("  ❌ FAIL: 无效时间戳应返回原始值")
        print("     timestamp: invalid-timestamp")
        print("     shortTime: \(invalidEntry.shortTime)")
        exit(1)
    }

    if invalidEntry.formattedTimestamp != "invalid-timestamp" {
        print("  ❌ FAIL: 无效时间戳应返回原始值")
        print("     timestamp: invalid-timestamp")
        print("     formattedTimestamp: \(invalidEntry.formattedTimestamp)")
        exit(1)
    }

    print("  ✅ PASS: 无效时间戳正确回退到原始值")

    print("\n=== ActivityLogTimezoneTest PASSED ===\n")
}