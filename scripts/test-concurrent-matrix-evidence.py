#!/usr/bin/env python3
"""Synthetic SQLite evidence regression; never opens CloudDrive or CD-Live."""
import importlib.util, pathlib, sqlite3, tempfile, types
spec=importlib.util.spec_from_file_location('matrix',pathlib.Path(__file__).with_name('test-concurrent-fixture-matrix.py'))
matrix=importlib.util.module_from_spec(spec);spec.loader.exec_module(matrix)
def execute(path,sql):
 with sqlite3.connect(path) as db: db.executescript(sql)
with tempfile.TemporaryDirectory(prefix='cd-matrix-evidence-') as tmp:
 root=pathlib.Path(tmp); args=types.SimpleNamespace(protocol='WebDAV',vault_db_directory=root)
 execute(root/'vfs.db', """CREATE TABLE vault_info(vault_id TEXT,base_path TEXT);
 INSERT INTO vault_info VALUES('fixture','/CD-Live-WebDAV');
 CREATE TABLE item_identities(stable_id TEXT,current_id TEXT);
 INSERT INTO item_identities VALUES('fp_owner','file_owner');""")
 execute(root/'sync_queue.db',"""CREATE TABLE sync_queue(id TEXT,started_at REAL,retry_count INTEGER,source_stable_id TEXT,file_id TEXT,vault_id TEXT); CREATE TABLE sync_wal_legacy_links(wal_operation_id TEXT,legacy_item_id TEXT);""")
 execute(root/'sync_v2.db', """CREATE TABLE sync_operations_wal(operation_id TEXT,phase TEXT,retry_count INTEGER,vault_id TEXT,object_id TEXT,last_error_code TEXT);
 CREATE TABLE sync_namespace_acceptances(operation_id TEXT,attempted INTEGER,state TEXT,vault_id TEXT,object_id TEXT,source_stable_id TEXT);""")
 obs={'file.bin':{'itemIdentifier':'fp_owner'}}
 q=matrix.queue_evidence(args,obs)
 assert matrix.no_queue(q,obs),q
 assert not matrix.pre_dispatch_proven(q,obs)
 execute(root/'sync_queue.db',"""INSERT INTO sync_queue VALUES('legacy',NULL,0,'fp_owner','file_owner','fixture'); INSERT INTO sync_wal_legacy_links VALUES('wal','legacy');""")
 execute(root/'sync_v2.db',"""INSERT INTO sync_operations_wal VALUES('wal','committed',0,'fixture','file_owner',NULL);
 INSERT INTO sync_namespace_acceptances VALUES('wal',0,'committed','fixture','file_owner','fp_owner');""")
 q=matrix.queue_evidence(args,obs)
 assert matrix.pre_dispatch_proven(q,obs),q
 assert not matrix.no_queue(q,obs)
 execute(root/'sync_v2.db',"""UPDATE sync_namespace_acceptances SET attempted=1;""")
 assert not matrix.pre_dispatch_proven(matrix.queue_evidence(args,obs),obs)
 execute(root/'sync_v2.db',"""UPDATE sync_namespace_acceptances SET attempted=0;""")
 execute(root/'sync_queue.db',"""UPDATE sync_queue SET started_at=1;""")
 assert not matrix.pre_dispatch_proven(matrix.queue_evidence(args,obs),obs)
 former=q['rows']
 execute(root/'vfs.db',"""UPDATE item_identities SET current_id=NULL;""")
 assert not matrix.no_queue(matrix.queue_evidence(args,obs),obs)
 assert not matrix.no_queue(matrix.queue_evidence(args,obs,former),obs)
 execute(root/'sync_queue.db',"""DELETE FROM sync_queue;""")
 execute(root/'sync_v2.db',"""UPDATE sync_operations_wal SET phase='succeeded'; UPDATE sync_namespace_acceptances SET state='confirmed';""")
 assert matrix.no_queue(matrix.queue_evidence(args,obs,former),obs)
 execute(root/'vfs.db',"""UPDATE vault_info SET base_path='/production';""")
 assert not matrix.queue_evidence(args,obs,former)['available']
 print('MATRIX EVIDENCE PASS clean queue, exact predispatch, attempted/started negatives, retired owner, wrong vault refusal')

# A transient old ciphertext count cannot pass, and a single apparently
# clean scan is not terminal when the observed identity or queue changes.
clock=[0.]
def sleep(seconds):clock[0]+=seconds
def run(samples,timeout=12):
 clock[0]=0.
 rows=iter(samples)
 return matrix.wait_final_convergence(lambda:next(rows),timeout,interval=3,
      monotonic=lambda:clock[0],sleep=sleep)
old={'proof':('old-bytes',),'summary':{'ready':False,'expected':0,'observed':1}}
first={'proof':('clean-rev1',),'summary':{'ready':True,'expected':0,'observed':0}}
last={'proof':('clean-rev2',),'summary':{'ready':True,'expected':0,'observed':0}}
result,seen,proved=run([old,first,last,last])
assert proved and len(seen)==4 and seen[0]['observed']==1 and result==last
result,seen,proved=run([old,first],timeout=3)
assert not proved and len(seen)==2 and seen[0]['observed']==1
prior={'row':{'object_id':'file_old','stable_id':'fp_old'},'physical_path':'/CD-Live-WebDAV/d/a/b.c9r'}
retired={'known':True,'object_id':'file_old','stable_id':'fp_old','exact_history':{
 'baseline_object_corroborated':True,'current_identity':[{'current_id':None}],
 'finder_retirement':[{'stable_id':'fp_old'}],'authority':[],'objects':[]}}
assert not matrix.terminal_delete_proven(retired,prior) # previous create alone/physical zero do not certify terminal
wal={'operation_type':'delete','phase':'succeeded','source_stable_id':'fp_old','target_path':prior['physical_path'],
     'generation':'exact-delete-generation','expected_base_etag':'"baseline"'}
obj={'object_id':'file_old','exact_wal':[wal]}
retired['exact_history']['objects']=[obj]
assert matrix.terminal_delete_proven(retired,prior)
for key,bad in [('source_stable_id','fp_replacement'),('target_path','/other'),('phase','committed'),('expected_base_etag','W/"weak"')]:
 prev=wal[key];wal[key]=bad
 assert not matrix.terminal_delete_proven(retired,prior),key
 wal[key]=prev
obj['object_id']='file_unrelated'
assert not matrix.terminal_delete_proven(retired,prior)
print('MATRIX FINAL EVIDENCE PASS delayed expected-zero observed, two stable observations required, exact retired DELETE rejects unrelated or weak receipts')
