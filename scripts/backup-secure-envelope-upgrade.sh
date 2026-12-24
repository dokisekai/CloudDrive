#!/bin/bash
set -euo pipefail
# Online SQLite snapshots of only the credential/registry databases that change
# encryption envelope format. No decrypt, no remote files, no user Keychain reads.
d=$(mktemp -d /private/tmp/clouddrive-envelope-backup.XXXXXX)
trap 'rm -rf "$d"' EXIT
app="$d/EnvelopeBackup.app"; mkdir -p "$app/Contents/MacOS"
cat >"$d/backup.swift" <<'SWIFT'
import Foundation
import SQLite3
import Darwin
guard CommandLine.arguments.contains("--perform-local-backup") else { exit(2) }
guard let group=FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:"5M96Q46T25.group.net.aabg.CloudDrive") else { print("App Group unavailable");exit(3) }
let root=group.appendingPathComponent(".CloudDrive",isDirectory:true)
let fm=FileManager.default
let dest=root.appendingPathComponent("UpgradeBackups",isDirectory:true).appendingPathComponent("before-envelope-v2-"+UUID().uuidString,isDirectory:true)
try fm.createDirectory(at:dest,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
func snapshot(_ source:URL,_ destination:URL)throws {
    var input:OpaquePointer?, output:OpaquePointer?
    guard sqlite3_open_v2(source.path,&input,SQLITE_OPEN_READONLY|SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK else {
        if let input {sqlite3_close(input)};throw NSError(domain:"Backup",code:1)
    }
    defer {sqlite3_close(input)}
    guard sqlite3_open_v2(destination.path,&output,SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE|SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK else {
        if let output {sqlite3_close(output)};throw NSError(domain:"Backup",code:2)
    }
    defer {sqlite3_close(output)}
    sqlite3_busy_timeout(input,5000);sqlite3_busy_timeout(output,5000)
    guard let handle=sqlite3_backup_init(output,"main",input,"main") else {throw NSError(domain:"Backup",code:3)}
    var rc:Int32=SQLITE_OK
    var waits=0
    repeat {
        rc=sqlite3_backup_step(handle,128)
        if rc==SQLITE_BUSY || rc==SQLITE_LOCKED { waits+=1;usleep(100000);if waits>=100 {break} }
    } while rc==SQLITE_OK || rc==SQLITE_BUSY || rc==SQLITE_LOCKED
    let end=sqlite3_backup_finish(handle)
    guard rc==SQLITE_DONE,end==SQLITE_OK else {throw NSError(domain:"Backup",code:4)}
    var stmt:OpaquePointer?
    guard sqlite3_prepare_v2(output,"PRAGMA integrity_check;",-1,&stmt,nil)==SQLITE_OK else {throw NSError(domain:"Backup",code:5)}
    defer {sqlite3_finalize(stmt)}
    guard sqlite3_step(stmt)==SQLITE_ROW,let text=sqlite3_column_text(stmt,0),String(cString:text)=="ok" else {throw NSError(domain:"Backup",code:6)}
    try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:destination.path)
    print("Verified encrypted database snapshot:",source.lastPathComponent)
}
for name in ["credentials.db","registry.db"] {
    let source=root.appendingPathComponent(name)
    guard fm.fileExists(atPath:source.path) else { print("Required database absent:",name);exit(4) }
    try snapshot(source,dest.appendingPathComponent(name))
}
let oldBaidu=root.appendingPathComponent("baidupan.db")
if fm.fileExists(atPath:oldBaidu.path) {try snapshot(oldBaidu,dest.appendingPathComponent("baidupan.db"))}
let drives=root.appendingPathComponent("drives.json")
if fm.fileExists(atPath:drives.path) {
    let target=dest.appendingPathComponent("drives.json");try fm.copyItem(at:drives,to:target);try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:target.path)
}
let cutoff=root.appendingPathComponent("webdav-logical-path-v2.cutoff")
if !fm.fileExists(atPath:cutoff.path) {
    try Data(String(Date().timeIntervalSince1970).utf8).write(to:cutoff,options:.withoutOverwriting)
    try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:cutoff.path)
}
print("Backup verified:",dest.path)
SWIFT
/usr/bin/swiftc "$d/backup.swift" -o "$app/Contents/MacOS/EnvelopeBackup"
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>net.aabg.CloudDrive.EnvelopeUpgradeBackup</string><key>CFBundleExecutable</key><string>EnvelopeBackup</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>
PLIST
cat >"$d/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/><key>com.apple.security.application-groups</key><array><string>5M96Q46T25.group.net.aabg.CloudDrive</string></array></dict></plist>
PLIST
id=$(security find-identity -p codesigning -v | awk '/Apple Development:/ && /"[[:space:]]*$/ {print $2;exit}')
test -n "$id"
codesign --force --sign "$id" --entitlements "$d/entitlements.plist" "$app"
codesign --verify --deep --strict "$app"
test "$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')" = "5M96Q46T25"
"$app/Contents/MacOS/EnvelopeBackup" --perform-local-backup
