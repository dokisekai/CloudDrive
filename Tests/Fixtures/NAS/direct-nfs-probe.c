// Test-only direct NFSv3 smoke probe, no system mount and no real data.
#include <nfsc/libnfs.h>
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
int main(int argc,char **argv) {
    if(argc!=2)return 2;
    struct nfs_context *n=nfs_init_context(); if(!n)return 2;
    int p=atoi(argv[1]);
    nfs_set_timeout(n,5000); nfs_set_autoreconnect(n,0);
    nfs_set_nfsport(n,p); nfs_set_mountport(n,p); nfs_set_version(n,3);
    nfs_set_uid(n,1000); nfs_set_gid(n,1000);
    int r=nfs_mount(n,"127.0.0.1","/fixture");
    printf("NFS direct mount: %d %s\n",r,r?nfs_get_error(n):"OK");
    if(!r){
        r=nfs_mkdir(n,"/probe"); printf("NFS direct mkdir: %d %s\n",r,r?nfs_get_error(n):"OK");
        if(!r){int du=nfs_mkdir(n,"/probe");printf("NFS duplicate mkdir: %d\n",du);r=nfs_rmdir(n,"/probe");printf("NFS rmdir: %d\n",r);if(du!=-EEXIST)r=-1;}
    }
    nfs_destroy_context(n);return r?1:0;
}
