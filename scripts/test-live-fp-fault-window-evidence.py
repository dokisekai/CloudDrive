#!/usr/bin/env python3
"""Pure synthetic proof gates only; never opens a live fixture or service."""
import copy, importlib.util, pathlib
spec=importlib.util.spec_from_file_location('window',pathlib.Path(__file__).with_name('test-live-fp-fault-window.py'))
W=importlib.util.module_from_spec(spec);spec.loader.exec_module(W)
row={'known':True,'object_id':'o','stable_id':'s','legacy':[{'source_stable_id':'s','id':'l','started_at':1,'retry_count':0}],'wal':[{'operation_id':'w','phase':'committed','retry_count':0}],'authority':[{'operation_id':'w','source_stable_id':'s','attempted':1,'state':'sending'}],'links':[{'wal_operation_id':'w','legacy_item_id':'l'}]}
assert W.exact_claim(row)==('o','s','w','l',1)
for key,index,field,value in [('legacy',0,'started_at',None),('legacy',0,'source_stable_id','other'),('authority',0,'attempted',0),('authority',0,'state','committed'),('authority',0,'source_stable_id','other'),('links',0,'wal_operation_id','other')]:
 r=copy.deepcopy(row);r[key][index][field]=value;assert not W.exact_claim(r),(key,field)
r=copy.deepcopy(row);r['legacy'][0]['started_at']=None;r['authority'][0].update(attempted=0,state='committed')
assert W.M.pre_dispatch_proven({'available':True,'rows':{'p':r}},['p'])
assert not W.M.pre_dispatch_proven({'available':True,'rows':{'p':row}},['p'])
path='/CD-Live-WebDAV/d/AA/closed.c9r';events=[{'id':'x','event':kind,'method':'PUT','path':path,'status':201} for kind in ('request-received','forwarded-upstream','upstream-response','response-dropped-after-upstream-2xx')]
assert W.valid_lost_http(events,'PUT',path)
assert not W.valid_lost_http(events,'PUT',path+'else')
assert not W.valid_lost_http(events[1:],'PUT',path)
assert not W.valid_lost_http([{'id':'x','event':'tcp-cut','status':201}],'PUT',path)
r=copy.deepcopy(events);r[2]['status']=503;assert not W.valid_lost_http(r,'PUT',path)
print('FAULT WINDOW EVIDENCE PASS exact claimed token + six negatives, dual-track never-dispatched, exact HTTP response-loss + four negatives')

before=copy.deepcopy(row);before['legacy'][0]['started_at']=None;before['authority'][0].update(attempted=0,state='committed')
base={'operation_id':'w','object_id':'o','source_stable_id':'s','operation_type':'createFile','state':'cancelled','attempted':0}
after={'exact_history':{'authority':[base]}}
assert W.deletion_admitted(before,after) and W.former_terminal(before,after)
assert not W.deletion_admitted(before,{'exact_history':{'authority':[]}})
wrong=copy.deepcopy(after);wrong['exact_history']['authority'][0]['source_stable_id']='other';assert not W.deletion_admitted(before,wrong)
attempted=copy.deepcopy(after);attempted['exact_history']['authority'][0]['attempted']=1;assert not W.deletion_admitted(before,attempted)
new={'operation_id':'delete','object_id':'o','source_stable_id':'s','operation_type':'delete','state':'committed','attempted':0}
held={'exact_history':{'authority':[base,new]}};assert W.deletion_admitted(before,held) and not W.former_terminal(before,held)
new['state']='confirmed';new['attempted']=1;assert W.former_terminal(before,held)
print('DELETE HISTORY GATE PASS exact old cancellation/new admitted delete; no missing/foreign/attempted cancellation, no premature final')

case=object.__new__(W.Case)
assert case.good({'CD终点/sentinel.bin':{'itemIdentifier':'fp_test','isExcludedFromSync':False}})
assert not case.good({'target/sentinel.bin':{'itemIdentifier':'fp_test','isExcludedFromSync':True}})
assert not case.good({'CD终点/sentinel.bin':{'itemIdentifier':'fp_test','isExcludedFromSync':None}})
print('NONEXCLUDED GATE PASS explicit false required; unknown and ignored refused')
