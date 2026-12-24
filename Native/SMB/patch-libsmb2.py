#!/usr/bin/env python3
"""Pinned libsmb2 7.0.0: expose explicit server-native replace flag; refuse reparse traversal."""
from pathlib import Path
import sys
root=Path(sys.argv[1])
p=root/'lib/libsmb2.c'
s=p.read_text()
needle='uint32_t desired_access,\n                    smb2_command_cb cb, void *cb_data)'
assert s.count(needle)==1
s=s.replace(needle,'uint32_t desired_access, int replace_existing,\n                    smb2_command_cb cb, void *cb_data)')
assert s.count('rn_info.replace_if_exist = 0;')==1
s=s.replace('rn_info.replace_if_exist = 0;','rn_info.replace_if_exist = replace_existing ? 1 : 0;')
a=s.index('int\nsmb2_rename_async(')
b=s.index('\nint\nsmb2_link_async',a)
rename=s[a:b]
rename=rename.replace('SMB2_DELETE,\n                                   cb','SMB2_DELETE, 0,\n                                   cb')
new=rename.replace('smb2_rename_async(struct smb2_context *smb2, const char *oldpath,\n                  const char *newpath, smb2_command_cb cb, void *cb_data)','smb2_rename_mode_async(struct smb2_context *smb2, const char *oldpath,\n                  const char *newpath, int replace_existing, smb2_command_cb cb, void *cb_data)').replace('SMB2_DELETE, 0,','SMB2_DELETE, replace_existing,')
s=s[:a]+rename+'\n'+new+s[b:]
s=s.replace('SMB2_FILE_LINK_INFORMATION,\n                                   SMB2_FILE_READ_ATTRIBUTES,\n                                   cb','SMB2_FILE_LINK_INFORMATION,\n                                   SMB2_FILE_READ_ATTRIBUTES, 0,\n                                   cb')
# Query the reparse point itself rather than resolving a potentially hostile link.
a=s.index('smb2_getinfo_async(struct smb2_context')
b=s.index('cr_req.create_options = 0;',a)
s=s[:b]+s[b:].replace('cr_req.create_options = 0;','cr_req.create_options = SMB2_FILE_OPEN_REPARSE_POINT;',1)
a=s.index('open_flags_to_create_request(')
b=s.index('        memset(req, 0,',a)
s=s[:b]+'''#ifdef O_NOFOLLOW
        if (flags & O_NOFOLLOW) create_options |= SMB2_FILE_OPEN_REPARSE_POINT;
#endif
'''+s[b:]
s=s.replace('if (status == SMB2_STATUS_STOPPED_ON_SYMLINK && fh->path) {','if (status == SMB2_STATUS_STOPPED_ON_SYMLINK && fh->path && !(fh->flags & O_NOFOLLOW)) {')
p.write_text(s)
p=root/'include/smb2/libsmb2.h'
s=p.read_text()
a=s.index('int smb2_rename(struct smb2_context')
b=s.index(';',a)+1
s=s[:b]+'''
/* CloudDrive: native SMB2 FileRenameInformation replacement mode. */
int smb2_rename_mode_async(struct smb2_context *smb2, const char *oldpath,
                 const char *newpath, int replace_existing, smb2_command_cb cb, void *cb_data);
int smb2_rename_mode(struct smb2_context *smb2, const char *oldpath,
                 const char *newpath, int replace_existing);
'''+s[b:]
p.write_text(s)
p=root/'lib/sync.c'
s=p.read_text()
a=s.index('int smb2_rename('); b=s.index('\n}',a)+2
func=s[a:b].replace('int smb2_rename(','int smb2_rename_mode(').replace('const char *newpath)','const char *newpath, int replace_existing)').replace('smb2_rename_async(smb2, oldpath, newpath,','smb2_rename_mode_async(smb2, oldpath, newpath, replace_existing,')
s=s[:b]+'\n\n'+func+s[b:]
p.write_text(s)
p=root/'lib/libsmb2.syms'
p.write_text(p.read_text().rstrip()+'\nsmb2_rename_mode\nsmb2_rename_mode_async\n')
