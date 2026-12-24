#!/usr/bin/env python3
"""Pinned libnfs macOS sandbox compatibility: use ephemeral client ports."""
from pathlib import Path
import sys
p=Path(sys.argv[1])/'lib/socket.c'
s=p.read_text()
old="\t{\n\t\tstruct sockaddr_storage ss;\n\t\tstruct sockaddr_in *sin;"
new="""#if defined(__APPLE__)
    /* CloudDrive is a non-root, sandboxed userspace client. Trying 512
     * reserved ports on macOS can repeatedly call getservbyport and hit EPERM.
     * Use the OS-assigned port; servers requiring privileged ports fail closed.
     * Keep the original opportunistic behavior for root and other platforms. */
    if (geteuid() == 0)
#endif
\t{\n\t\tstruct sockaddr_storage ss;\n\t\tstruct sockaddr_in *sin;"""
old_errno="if (rc != 0 && errno == EACCES)"
new_errno="if (rc != 0 && (errno == EACCES || errno == EPERM))"
if new in s and new_errno in s: sys.exit(0)
assert s.count(old)==1 and s.count(old_errno)==1, "Pinned libnfs source changed; review patch"
p.write_text(s.replace(old,new,1).replace(old_errno,new_errno,1))
