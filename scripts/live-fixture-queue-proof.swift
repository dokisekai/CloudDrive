import Foundation
import SQLite3
import CryptoKit

let allow: [String: String] = [
 "WebDAV":"19C05077-4BB0-4968-9256-F7E703421AB5", "S3":"7A39038B-F6BE-4C47-81BC-EA69ECE0A1D6",
 "FTP":"A439BC6B-E139-4297-8C32-EC39C3EF7394", "SMB":"92C30583-A633-428D-936F-A90355EBAD88",
 "NFS":"AEB5B690-59AA-4281-945A-08A1BC35674C"]
func fail(_ reason: String) -> Never {
 let data = try! JSONSerialization.data(withJSONObject:["available":false,"reason":reason])
 FileHandle.standardOutput.write(data); exit(1)
}
struct QueryError: Error { let reason: String }
func openDB(_ url: URL) throws -> OpaquePointer {
 var db: OpaquePointer?
 guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK, let db else {throw QueryError(reason:"Read-only open failed")}
 sqlite3_busy_timeout(db,1000)
 return db
}
func rows(_ db: OpaquePointer, _ sql: String, _ args: [String] = []) throws -> [[String:Any]] {
 var stmt: OpaquePointer?
 guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK, let stmt else {throw QueryError(reason:"Query prepare failed: "+String(cString:sqlite3_errmsg(db)))}
 defer {sqlite3_finalize(stmt)}
 for (i,arg) in args.enumerated() { sqlite3_bind_text(stmt,Int32(i+1),arg,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self)) }
 var result=[[String:Any]]()
 while true {
  let rc=sqlite3_step(stmt)
  if rc==SQLITE_DONE {return result}
  guard rc==SQLITE_ROW else {throw QueryError(reason:"Query failed: "+String(cString:sqlite3_errmsg(db)))}
  var row=[String:Any]()
  for n in 0..<sqlite3_column_count(stmt) {
   let name=String(cString:sqlite3_column_name(stmt,n))
   switch sqlite3_column_type(stmt,n) {
    case SQLITE_INTEGER: row[name]=sqlite3_column_int64(stmt,n)
    case SQLITE_FLOAT: row[name]=sqlite3_column_double(stmt,n)
    case SQLITE_NULL: row[name]=NSNull()
    default: row[name]=sqlite3_column_text(stmt,n).map{String(cString:$0)} ?? ""
   }
  }
  result.append(row)
 }
}
// Opt-in exact history: authority is append-only even when WAL is archived.
// Do not infer a historical WAL generation UUID from slot_generation or time.
func exactHistory(vfs: OpaquePointer, wal: OpaquePointer, vid: String, sid: String, mapped: [[String:Any]], formerObject: String?) throws -> [String:Any] {
 guard sid.range(of:"^fp_[0-9A-Fa-f-]{36}$",options:.regularExpression) != nil else {throw QueryError(reason:"Invalid exact stable identity")}
 let history=try rows(wal,"""
 SELECT a.sequence,a.operation_id,a.object_id,a.source_stable_id,a.operation_type,
 a.accepted_parent_id,a.accepted_target_path,a.accepted_source_path,a.current_target_path,
 a.slot_generation,a.state,a.attempted,a.legacy_item_id,a.confirmed_etag,
 w.generation AS wal_generation,w.phase AS wal_phase,w.retry_count AS wal_retry_count,
 w.expected_base_etag AS wal_base_etag,w.source_path AS wal_source_path,w.target_path AS wal_target_path
 FROM sync_namespace_acceptances a LEFT JOIN sync_operations_wal w
   ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id
 WHERE a.vault_id=? AND a.source_stable_id=? ORDER BY a.sequence
 """,[vid,sid])
 let owners=try rows(vfs,"SELECT object_id,stable_id,remote_path,hidden_token,retired FROM vfs_file_slot_owners WHERE stable_id=?",[sid])
 let priorPaths=try rows(vfs,"SELECT object_id,stable_id,remote_path FROM vfs_file_slot_prior_paths WHERE stable_id=? ORDER BY object_id,remote_path",[sid])
 let retired=try rows(vfs,"SELECT revision,stable_id FROM finder_retirement_events WHERE stable_id=?",[sid])
 var objectIds=Set(history.compactMap{$0["object_id"] as? String}+owners.compactMap{$0["object_id"] as? String}+priorPaths.compactMap{$0["object_id"] as? String}+mapped.compactMap{$0["current_id"] as? String})
 // A former key supplied by the caller is not identity evidence. If a path-keyed
 // predecessor was relocated, the archived authority/slot or current map must
 // corroborate it. Never disclose another owner's tombstone on a reused key.
 let baselineCorroborated=formerObject.map{objectIds.contains($0)} ?? false
 objectIds=Set(objectIds.filter{!$0.isEmpty})
 var details=[[String:Any]]()
 for oid in objectIds.sorted() {
  let exactWAL=try rows(wal,"SELECT operation_id,operation_type,generation,source_stable_id,phase,retry_count,source_path,target_path,expected_base_etag,last_error_code FROM sync_operations_wal WHERE vault_id=? AND object_id=? AND source_stable_id=? ORDER BY operation_id",[vid,oid,sid])
  let move=try rows(wal,"SELECT operation_id,legacy_item_id,acceptance_id,source_path,target_path,predecessor_operation_id,committed_source_etag FROM sync_namespace_file_moves WHERE vault_id=? AND object_id=? AND stable_id=? ORDER BY operation_id",[vid,oid,sid])
  let deletion=try rows(wal,"SELECT operation_id,legacy_item_id,acceptance_id,target_path,predecessor_operation_id FROM sync_namespace_file_deletions WHERE vault_id=? AND object_id=? AND stable_id=? ORDER BY operation_id",[vid,oid,sid])
  let conflicting=try rows(wal,"SELECT 1 AS conflicting FROM sync_namespace_acceptances WHERE vault_id=? AND object_id=? AND (source_stable_id IS NULL OR source_stable_id<>?) LIMIT 1",[vid,oid,sid])
  let otherCurrent=try rows(vfs,"SELECT 1 AS conflicting FROM item_identities WHERE current_id=? AND stable_id<>? LIMIT 1",[oid,sid])
  // Tombstones have no stable_id. Show only an exact owner candidate when no
  // competing authority/current identity exists and a captured delete path fits.
  var tombstones=[[String:Any]]()
  if conflicting.isEmpty && otherCurrent.isEmpty {
   let deletePaths=Set(history.filter{$0["object_id"] as? String==oid && $0["operation_type"] as? String=="delete"}.compactMap{$0["accepted_target_path"] as? String}+deletion.compactMap{$0["target_path"] as? String})
   for path in deletePaths.sorted() {
    tombstones += try rows(wal,"SELECT tombstone_id,object_id,remote_path,base_etag,remote_confirmed,deleted_at,retention_until FROM sync_tombstones WHERE vault_id=? AND object_id=? AND remote_path=? ORDER BY tombstone_id",[vid,oid,path])
   }
  }
  details.append(["object_id":oid,"exact_wal":exactWAL,"file_moves":move,"file_deletions":deletion,"tombstone_candidates":tombstones,"tombstone_owner_ambiguous":!conflicting.isEmpty || !otherCurrent.isEmpty])
 }
 return ["current_identity":mapped,"finder_retirement":retired,"baseline_object_corroborated":baselineCorroborated,"authority":history,"slot_owners":owners,"prior_paths":priorPaths,"objects":details]
}

do {
 let data=FileHandle.standardInput.readDataToEndOfFile()
 guard data.count < 4_000_000, let request=try JSONSerialization.jsonObject(with:data) as? [String:Any],
 let p=request["protocol"] as? String, let vid=allow[p],
 let run=request["run"] as? String, run.range(of:"^(CD-concurrent-[0-9A-Za-z-]{8,80}|CD-matrix-b31-gui-[0-9A-Za-z-]{8,80})$",options:.regularExpression) != nil,
 let observations=request["observations"] as? [String:String], observations.count <= 2000,
 let group=FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:"5M96Q46T25.group.net.aabg.CloudDrive") else {fail("Invalid isolated fixture request")}
 let hash=SHA256.hash(data:Data(vid.utf8)).map{String(format:"%02x",$0)}.joined()
 let dir=group.appendingPathComponent(".CloudDrive/Vaults/"+hash)
 let vfs=try openDB(dir.appendingPathComponent("vfs.db")); defer {sqlite3_close(vfs)}
 let queue=try openDB(dir.appendingPathComponent("sync_queue.db")); defer {sqlite3_close(queue)}
 let wal=try openDB(dir.appendingPathComponent("sync_v2.db")); defer {sqlite3_close(wal)}
 let vault=try rows(vfs,"SELECT vault_id,base_path FROM vault_info")
 guard vault.count==1, vault[0]["vault_id"] as? String==vid,
 let base=vault[0]["base_path"] as? String, URL(fileURLWithPath:base).lastPathComponent=="CD-Live-"+p else {fail("Exact vault binding failed")}
 let root=try rows(vfs,"SELECT id,remote_path FROM directories WHERE id='ROOT'")
 guard root.count==1, (root[0]["remote_path"] as? String)?.hasPrefix("/CD-Live-"+p+"/")==true else {fail("Exact root binding failed")}
 // Dedicated read-only aggregate for the one known S3 fault-window fixture.
 // Preserve the existing per-item output and never traverse any other vault.
 if request["aggregate"] as? Bool == true {
  guard p=="S3", run.range(of:"^CD-concurrent-window-[0-9a-f]{32}$",options:.regularExpression) != nil,
        observations.isEmpty, (request["former"] as? [String:[String:Any]] ?? [:]).isEmpty else {fail("Exact S3 aggregate requires empty observations and unique window run")}
  func count(_ db:OpaquePointer,_ sql:String,_ args:[String]=[]) throws -> Int64 {
   let result=try rows(db,sql,args)
   guard result.count==1,let total=result[0]["total"] as? Int64,total>=0 else {throw QueryError(reason:"Invalid exact aggregate count")}
   return total
  }
  // This database directory is dedicated to the verified vault; any unexpected
  // legacy row is a reason to stop, not to exclude it silently.
  let legacy=try count(queue,"SELECT COUNT(*) AS total FROM sync_queue")
  let active=try count(queue,"SELECT COUNT(*) AS total FROM sync_queue WHERE started_at IS NOT NULL")
  let walPending=try count(wal,"SELECT COUNT(*) AS total FROM sync_operations_wal WHERE vault_id=? AND phase NOT IN ('succeeded','cancelled') AND NOT (phase='failed' AND COALESCE(last_error_code,'')='superseded-by-delete')",[vid])
  let authority=try count(wal,"SELECT COUNT(*) AS total FROM sync_namespace_acceptances WHERE vault_id=? AND state NOT IN ('confirmed','cancelled')",[vid])
  let result=try JSONSerialization.data(withJSONObject:["available":true,"protocol":p,"vault_id":vid,"legacy_total":legacy,"legacy_active":active,"wal_nonterminal":walPending,"authority_nonterminal":authority],options:[.sortedKeys])
  FileHandle.standardOutput.write(result);exit(0)
 }
 let former=request["former"] as? [String:[String:Any]] ?? [:]
 let historyRequested=request["faultHistory"] as? Bool == true
 guard !historyRequested || (run.hasPrefix("CD-concurrent-") && observations.count <= 100) else {fail("Exact fault history requires scoped concurrent run and <=100 items")}
 var out=[String:[String:Any]]()
 for (rel,sid) in observations {
  guard !rel.hasPrefix("/"), !rel.split(separator:"/").contains(".."), !sid.isEmpty else {out[rel]=["known":false];continue}
  let mapped=try rows(vfs,"SELECT current_id FROM item_identities WHERE stable_id=?",[sid])
  let historic: [String:Any]? = historyRequested ? try exactHistory(vfs:vfs,wal:wal,vid:vid,sid:sid,mapped:mapped,formerObject:former[rel]?["object_id"] as? String) : nil
  let oid: String
  if let old=former[rel] {
   guard old["known"] as? Bool==true, old["stable_id"] as? String==sid, let original=old["object_id"] as? String else {out[rel]=["known":false];continue}
   if let historic, historic["baseline_object_corroborated"] as? Bool != true {out[rel]=["known":false,"stable_id":sid,"exact_history":historic];continue}
   oid=original
  } else {
   guard mapped.count==1, let current=mapped[0]["current_id"] as? String,!current.isEmpty else {
    if let historic {out[rel]=["known":false,"stable_id":sid,"exact_history":historic]} else {out[rel]=["known":false]};continue
   }
   oid=current
  }
  let legacy=try rows(queue,"SELECT id,started_at,retry_count,source_stable_id FROM sync_queue WHERE file_id=? AND (vault_id=? OR vault_id IS NULL) ORDER BY id",[oid,vid])
  let current=try rows(wal,"SELECT operation_id,phase,retry_count FROM sync_operations_wal WHERE vault_id=? AND object_id=? AND phase NOT IN ('succeeded','cancelled') AND NOT (phase='failed' AND COALESCE(last_error_code,'')='superseded-by-delete')",[vid,oid])
  let attempts=current.isEmpty ? [] : try rows(wal,"SELECT operation_id,attempted,state,source_stable_id FROM sync_namespace_acceptances WHERE vault_id=? AND object_id=? AND state NOT IN ('confirmed','cancelled') ORDER BY operation_id",[vid,oid])
  let links=current.isEmpty ? [] : try rows(queue,"SELECT l.wal_operation_id,l.legacy_item_id FROM sync_wal_legacy_links l JOIN sync_queue q ON q.id=l.legacy_item_id WHERE q.file_id=? AND (q.vault_id=? OR q.vault_id IS NULL) ORDER BY l.legacy_item_id",[oid,vid])
  var info: [String:Any] = ["known":true,"stable_id":sid,"object_id":oid,"legacy":legacy,"wal":current,"authority":attempts,"links":links]
  if let historic {info["exact_history"]=historic}
  if run.hasPrefix("CD-matrix-b31-gui-") || (historyRequested && mapped.first?["current_id"] as? String==oid) {
   let file=try rows(vfs,"SELECT id,name,parent_id,size,encrypted_name,remote_path FROM files WHERE id=?",[oid])
   let directory=try rows(vfs,"SELECT id,name,parent_id,encrypted_id,remote_path FROM directories WHERE id=?",[oid])
   if file.count==1 {info["file"]=file[0]} else if directory.count==1 {info["directory"]=directory[0]}
  }
  out[rel]=info
 }
 let result=try JSONSerialization.data(withJSONObject:["available":true,"rows":out],options:[.sortedKeys])
 FileHandle.standardOutput.write(result)
} catch let error as QueryError {fail(error.reason)} catch {fail(String(describing:error))}
