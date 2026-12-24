#!/usr/bin/env python3
"""Compile the real read-only history function against independent in-memory SQLite.
No App Group path is used, no production/fixture file or network is opened.
"""
import pathlib, subprocess, tempfile
source=pathlib.Path(__file__).with_name('live-fixture-queue-proof.swift').read_text().split('\ndo {')[0]
harness=r'''
func DB(_ sql:String) throws -> OpaquePointer {
 var db:OpaquePointer?;precondition(sqlite3_open(":memory:",&db)==SQLITE_OK)
 guard let db else {fatalError()};precondition(sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK);return db
}
let sid="fp_00000000-0000-0000-0000-000000000001", other="fp_00000000-0000-0000-0000-000000000002"
let vfs=try DB("""
CREATE TABLE item_identities(stable_id TEXT,current_id TEXT); INSERT INTO item_identities VALUES('\(sid)',NULL),('\(other)','reused');
CREATE TABLE vfs_file_slot_owners(object_id TEXT,stable_id TEXT,remote_path TEXT,hidden_token TEXT,retired INTEGER); INSERT INTO vfs_file_slot_owners VALUES('old','\(sid)','/CD-Live-WebDAV/d/source','token',1);
CREATE TABLE vfs_file_slot_prior_paths(object_id TEXT,stable_id TEXT,remote_path TEXT); INSERT INTO vfs_file_slot_prior_paths VALUES('old','\(sid)','/CD-Live-WebDAV/d/before');
CREATE TABLE finder_retirement_events(revision INTEGER,stable_id TEXT); INSERT INTO finder_retirement_events VALUES(5,'\(sid)');
""")
let wal=try DB("""
CREATE TABLE sync_namespace_acceptances(sequence INTEGER, vault_id TEXT,operation_id TEXT,object_id TEXT,source_stable_id TEXT,operation_type TEXT,accepted_parent_id TEXT,accepted_target_path TEXT,accepted_source_path TEXT,current_target_path TEXT,slot_generation INTEGER,state TEXT,attempted INTEGER,legacy_item_id TEXT,confirmed_etag TEXT);
INSERT INTO sync_namespace_acceptances VALUES(1,'v','move','old','\(sid)','move','parent','/CD-Live-WebDAV/d/target','/CD-Live-WebDAV/d/source','/CD-Live-WebDAV/d/target',2,'confirmed',1,'l1','etag'),(2,'v','delete','old','\(sid)','delete','parent','/CD-Live-WebDAV/d/target',NULL,'/CD-Live-WebDAV/d/target',2,'confirmed',1,'l2',NULL),(3,'v','foreign','old','\(other)','createFile','parent','/wrong',NULL,'/wrong',3,'confirmed',1,'l3',NULL),(4,'outside','outside','old','\(sid)','delete','parent','/outside',NULL,'/outside',4,'confirmed',1,'l4',NULL);
CREATE TABLE sync_operations_wal(operation_id TEXT,vault_id TEXT,object_id TEXT,source_stable_id TEXT,generation TEXT,phase TEXT,retry_count INTEGER,expected_base_etag TEXT,source_path TEXT,target_path TEXT,operation_type TEXT,last_error_code TEXT);
INSERT INTO sync_operations_wal VALUES('delete','v','old','\(sid)','generation-delete','succeeded',0,'etag',NULL,'/CD-Live-WebDAV/d/target','delete',NULL),('move','v','old','\(other)','forged','succeeded',0,'wrong',NULL,'/wrong','move',NULL);
CREATE TABLE sync_namespace_file_moves(operation_id TEXT,legacy_item_id TEXT,acceptance_id TEXT,source_path TEXT,target_path TEXT,predecessor_operation_id TEXT,committed_source_etag TEXT,vault_id TEXT,object_id TEXT,stable_id TEXT);
INSERT INTO sync_namespace_file_moves VALUES('move','l1','a1','/CD-Live-WebDAV/d/source','/CD-Live-WebDAV/d/target',NULL,'etag','v','old','\(sid)');
CREATE TABLE sync_namespace_file_deletions(operation_id TEXT,legacy_item_id TEXT,acceptance_id TEXT,target_path TEXT,predecessor_operation_id TEXT,vault_id TEXT,object_id TEXT,stable_id TEXT);
INSERT INTO sync_namespace_file_deletions VALUES('delete','l2','a2','/CD-Live-WebDAV/d/target','move','v','old','\(sid)');
CREATE TABLE sync_tombstones(tombstone_id TEXT,vault_id TEXT,object_id TEXT,remote_path TEXT,base_etag TEXT,remote_confirmed INTEGER,deleted_at REAL,retention_until REAL);
INSERT INTO sync_tombstones VALUES('t','v','old','/CD-Live-WebDAV/d/target','etag',1,10,20),('other','v','old','/wrong','other',1,10,20),('foreign','outside','old','/CD-Live-WebDAV/d/target','other',1,10,20);
""")
let mapped=try rows(vfs,"SELECT current_id FROM item_identities WHERE stable_id=?",[sid])
func query(_ former:String) throws -> [String:Any] {try exactHistory(vfs:vfs,wal:wal,vid:"v",sid:sid,mapped:mapped,formerObject:former)}
let h=try query("old"), a=h["authority"] as! [[String:Any]], o=h["objects"] as! [[String:Any]]
precondition(h["baseline_object_corroborated"] as! Bool)
precondition(a.count==2 && a[0]["operation_id"] as? String=="move" && a[0]["wal_generation"] is NSNull && a[1]["wal_generation"] as? String=="generation-delete")
precondition(o.count==1 && (o[0]["tombstone_owner_ambiguous"] as! Bool) && (o[0]["tombstone_candidates"] as! [[String:Any]]).isEmpty)
precondition((h["finder_retirement"] as! [[String:Any]]).count==1)
let bad=try query("reused");precondition(!(bad["baseline_object_corroborated"] as! Bool))
precondition(sqlite3_exec(wal,"DELETE FROM sync_namespace_acceptances WHERE operation_id='foreign'",nil,nil,nil)==SQLITE_OK)
let clean=try query("old"), cleanObjects=clean["objects"] as! [[String:Any]], tombstones=cleanObjects[0]["tombstone_candidates"] as! [[String:Any]]
precondition(tombstones.count==1 && tombstones[0]["tombstone_id"] as? String=="t")
print("EXACT HISTORY PASS retired owner, archived WAL null, wrong stable/vault excluded, no key-only tombstone, forged former refused, exact delete candidate")
'''
with tempfile.TemporaryDirectory(prefix='cd-queue-history-synthetic-') as temp:
 p=pathlib.Path(temp);swift=p/'main.swift';swift.write_text(source+harness)
 subprocess.run(['swiftc',str(swift),'-o',str(p/'test')],check=True)
 subprocess.run([str(p/'test')],check=True)
