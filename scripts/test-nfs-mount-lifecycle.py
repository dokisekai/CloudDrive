#!/usr/bin/env python3
"""Read-only direct NFSv3 loopback fixture mount churn stress. No remote writes."""
import argparse, ctypes, os, pathlib, tempfile, time
p=argparse.ArgumentParser();p.add_argument('--bridge',type=pathlib.Path,required=True);p.add_argument('--port',type=int,required=True);p.add_argument('--mount-port',type=int);p.add_argument('--count',type=int,default=3000);p.add_argument('--interval',type=float,default=0);p.add_argument('--pooled',action='store_true');args=p.parse_args()
if not 1024<=args.port<=65535 or not 1<=args.count<=10000:raise SystemExit('Invalid isolated fixture stress parameters')
mount=args.mount_port or args.port
if not 1024<=mount<=65535 or args.bridge.name!='libCloudDriveNFS.dylib':raise SystemExit('Refuse unexpected endpoint or bridge')
bridge=ctypes.CDLL(str(args.bridge.resolve()));execute=bridge.cd_nfs_execute
execute.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_int32,ctypes.c_int32,ctypes.c_int32,
 ctypes.c_uint32,ctypes.c_uint32,ctypes.c_int32,ctypes.c_char_p,ctypes.c_char_p,ctypes.c_char_p,
 ctypes.c_int64,ctypes.c_void_p,ctypes.c_void_p]
execute.restype=ctypes.c_int32
start=time.monotonic()
session=ctypes.c_void_p()
if args.pooled:
 opener=bridge.cd_nfs_session_open
 opener.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_int32,ctypes.c_int32,ctypes.c_int32,ctypes.c_uint32,ctypes.c_uint32,ctypes.c_void_p,ctypes.c_void_p,ctypes.POINTER(ctypes.c_void_p)]
 opener.restype=ctypes.c_int32
 run=bridge.cd_nfs_session_execute_progress
 run.argtypes=[ctypes.c_void_p,ctypes.c_int32,ctypes.c_char_p,ctypes.c_char_p,ctypes.c_char_p,ctypes.c_int64,
   ctypes.c_void_p,ctypes.c_void_p,ctypes.c_void_p,ctypes.POINTER(ctypes.c_int32)]
 run.restype=ctypes.c_int32
 close=bridge.cd_nfs_session_close;close.argtypes=[ctypes.c_void_p,ctypes.c_int32];close.restype=None
 rc=opener(b'127.0.0.1',b'/fixture',3,args.port,mount,1000,1000,None,None,ctypes.byref(session))
 if rc:raise SystemExit(f'Initial pooled mount failed: {rc}')
with tempfile.TemporaryDirectory(prefix='cd-nfs-mount-stress-') as temp:
 for i in range(args.count):
  listing=pathlib.Path(temp)/f'list-{i}'
  if args.pooled:
   dispatched=ctypes.c_int32()
   rc=run(session,0,b'/',b'',os.fsencode(listing),1048576,None,None,None,ctypes.byref(dispatched))
  else:rc=execute(b'127.0.0.1',b'/fixture',3,args.port,mount,1000,1000,0,b'/',b'',os.fsencode(listing),1048576,None,None)
  if rc:
   print(f'READ_ONLY_MOUNT_STRESS_FAIL index={i} rc={rc} elapsed={time.monotonic()-start:.3f}',flush=True)
   if args.pooled:close(session,0)
   raise SystemExit(1)
  listing.unlink()
  if (i+1)%200==0 or args.count<20: print(f'READ_ONLY_MOUNT_STRESS_OK count={i+1} elapsed={time.monotonic()-start:.3f}',flush=True)
  if args.interval:time.sleep(args.interval)
if args.pooled:close(session,1)
print(f'READ_ONLY_MOUNT_STRESS_COMPLETE count={args.count} elapsed={time.monotonic()-start:.3f}')
