/* Native NFS transport bridge: independent of CloudDrive UI/VFS.
 * Uses linked libnfs public API (LGPL-2.1-or-later dependency).
 * No system mounts; one bounded connection per request.
 */
#include <nfsc/libnfs.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <limits.h>

enum { CD_NFS_LIST, CD_NFS_READ, CD_NFS_WRITE, CD_NFS_MKDIR, CD_NFS_RMDIR, CD_NFS_UNLINK, CD_NFS_RENAME, CD_NFS_READ_RANGE };
static int checked_stat(struct nfs_context *ctx,const char *path,struct nfs_stat_64 *out) {
    int r=nfs_lstat64(ctx,path,out); if(r)return r;
    return S_ISLNK(out->nfs_mode)?-EACCES:0;
}
/* Reject symlink ancestors rather than treating them as part of a mounted tree. */
static int validate_parent(struct nfs_context *ctx,const char *path) {
    if(!path||path[0]!='/'||strlen(path)>4096)return -EINVAL;
    char tmp[4097]; strcpy(tmp,path);
    struct nfs_stat_64 s;
    for(char *p=tmp+1;*p;p++)if(*p=='/'){
        *p=0;
        int r=checked_stat(ctx,tmp,&s); *p='/';
        if(r)return r;
        if(!S_ISDIR(s.nfs_mode))return -ENOTDIR;
    }
    return 0;
}
static int same(const struct nfs_stat_64 *a,const struct nfs_stat_64 *b) {
    return a->nfs_dev==b->nfs_dev && a->nfs_ino==b->nfs_ino && a->nfs_size==b->nfs_size &&
    a->nfs_mtime==b->nfs_mtime && a->nfs_mtime_nsec==b->nfs_mtime_nsec &&
    a->nfs_ctime==b->nfs_ctime && a->nfs_ctime_nsec==b->nfs_ctime_nsec;
}
typedef int32_t (*cd_nfs_cancel)(void *);
typedef void (*cd_nfs_progress)(void*, int64_t);
static int listing(struct nfs_context *n,const char *path,const char *local,int64_t maximum,void *opaque,cd_nfs_cancel cancel) {
    struct nfsdir *dir=NULL; struct nfs_stat_64 s;
    int r=checked_stat(n,path,&s); if(r)return r;
    if(!S_ISDIR(s.nfs_mode))return -ENOTDIR;
    r=nfs_opendir(n,path,&dir); if(r)return r;
    FILE *f=fopen(local,"wbx"); if(!f){nfs_closedir(n,dir);return -errno;}
    struct nfsdirent *e; int64_t written=0;
    while((e=nfs_readdir(n,dir))) {
        if(cancel&&cancel(opaque)){r=-ECANCELED;break;}
        if(!strcmp(e->name,".")||!strcmp(e->name,".."))continue;
        size_t len=strlen(e->name); if(!len||len>1024||strchr(e->name,'/')){r=-EINVAL;break;}
        char child[8192]; int k=snprintf(child,sizeof(child),"%s%s%s",path,strcmp(path,"/")?"/":"",e->name);
        if(k<0||k>=(int)sizeof(child)){r=-ENAMETOOLONG;break;}
        r=checked_stat(n,child,&s); if(r)break;
        const char type=S_ISDIR(s.nfs_mode)?'D':S_ISREG(s.nfs_mode)?'F':'?';
        if(type=='?'){r=-ENOTSUP;break;}
        written+=(int64_t)(2*len+40);
        if(maximum>=0&&written>maximum){r=-EFBIG;break;}
        if(fprintf(f,"%c\t%llu\t",type,(unsigned long long)(type=='D'?0:s.nfs_size))<0){r=-EIO;break;}
        for(size_t i=0;i<len;i++)if(fprintf(f,"%02x",(unsigned char)e->name[i])<0){r=-EIO;break;}
        if(r||fputc('\n',f)==EOF){r=-EIO;break;}
    }
    nfs_closedir(n,dir); if(fclose(f)&&!r)r=-EIO; return r;
}
static int read_remote(struct nfs_context *n,const char *path,const char *local,int64_t maximum,void *opaque,cd_nfs_cancel cancel) {
    struct nfs_stat_64 a,b; int r=checked_stat(n,path,&a); if(r)return r;
    if(!S_ISREG(a.nfs_mode))return -EINVAL;
    if(maximum>=0&&a.nfs_size>(uint64_t)maximum)return -EFBIG;
    struct nfsfh *h=NULL; r=nfs_open(n,path,O_RDONLY|O_NOFOLLOW,&h); if(r)return r;
    FILE *f=fopen(local,"wbx"); if(!f){nfs_close(n,h);return -errno;}
    char buf[65536]; uint64_t total=0;
    r=nfs_fstat64(n,h,&b); if(!r&&!same(&a,&b))r=-ESTALE;
    while(!r){if(cancel&&cancel(opaque)){r=-ECANCELED;break;}int got=nfs_read(n,h,buf,sizeof(buf));if(got<0){r=got;break;}if(!got)break;
        total+=(uint64_t)got;
        if(maximum>=0&&total>(uint64_t)maximum){r=-EFBIG;break;}
        if(fwrite(buf,1,got,f)!=(size_t)got){r=-EIO;break;}
    }
    if(!r){r=nfs_fstat64(n,h,&b);if(!r&&(!same(&a,&b)||total!=a.nfs_size))r=-ESTALE;}
    if(!r){r=checked_stat(n,path,&b);if(!r&&!same(&a,&b))r=-ESTALE;}
    int close=nfs_close(n,h); if(!r&&close)r=close;
    if(fclose(f)&&!r)r=-EIO; return r;
}
/* Operation 7 extends the existing ABI: other = remote offset, maximum = exact length. */
static int read_range(struct nfs_context*n,const char*path,const char*local,const char*offset,int64_t length,void*opaque,cd_nfs_cancel cancel){
    if(!offset||!*offset||length<=0||length>32*1024*1024)return -EINVAL;
    for(const char*p=offset;*p;p++)if(*p<'0'||*p>'9')return -EINVAL;
    errno=0;uint64_t start=strtoull(offset,NULL,10);
    if(errno==ERANGE||start>(uint64_t)INT64_MAX-(uint64_t)length)return -EINVAL;
    struct nfs_stat_64 a,b;int r=checked_stat(n,path,&a);if(r)return r;
    if(!S_ISREG(a.nfs_mode))return -EINVAL;
    if(start+(uint64_t)length>a.nfs_size)return -ESTALE;
    if(cancel&&cancel(opaque))return -ECANCELED;
    struct nfsfh*h=NULL;r=nfs_open(n,path,O_RDONLY|O_NOFOLLOW,&h);if(r)return r;
    int fd=open(local,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);if(fd<0){r=-errno;nfs_close(n,h);return r;}
    FILE*f=fdopen(fd,"wb");if(!f){r=-errno;close(fd);unlink(local);nfs_close(n,h);return r;}
    r=nfs_fstat64(n,h,&b);if(!r&&(!S_ISREG(b.nfs_mode)||!same(&a,&b)))r=-ESTALE;
    char buf[65536];uint64_t total=0;
    while(!r&&total<(uint64_t)length){
        if(cancel&&cancel(opaque)){r=-ECANCELED;break;}
        uint64_t remaining=(uint64_t)length-total;size_t count=remaining<sizeof(buf)?(size_t)remaining:sizeof(buf);
        int got=nfs_pread(n,h,buf,count,start+total);if(got<=0){r=got<0?got:-ESTALE;break;}
        if((size_t)got>count||fwrite(buf,1,(size_t)got,f)!=(size_t)got){r=-EIO;break;}
        total+=(uint64_t)got;
    }
    if(!r&&cancel&&cancel(opaque))r=-ECANCELED;
    if(!r){r=nfs_fstat64(n,h,&b);if(!r&&(!S_ISREG(b.nfs_mode)||!same(&a,&b)||total!=(uint64_t)length))r=-ESTALE;}
    if(!r){r=checked_stat(n,path,&b);if(!r&&!same(&a,&b))r=-ESTALE;}
    int result=nfs_close(n,h);if(!r&&result)r=result;
    if(fclose(f)&&!r)r=-EIO;if(!r&&cancel&&cancel(opaque))r=-ECANCELED;
    if(r)unlink(local);return r;
}
static int write_remote(struct nfs_context *n,const char *path,const char *local,void *opaque,cd_nfs_cancel cancel,cd_nfs_progress progress) {
    FILE *f=fopen(local,"rb");if(!f)return -errno;
    struct nfsfh *h=NULL;int r=nfs_open2(n,path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600,&h);
    if(r){fclose(f);return r;}
    char buf[65536];int64_t sent=0;
    while(!r){if(cancel&&cancel(opaque)){r=-ECANCELED;break;}size_t got=fread(buf,1,sizeof(buf),f);if(!got){if(ferror(f))r=-EIO;break;}
        size_t off=0;while(off<got){int w=nfs_write(n,h,buf+off,got-off);if(w<=0){r=w<0?w:-EIO;break;}off+=(size_t)w;sent+=w;if(progress)progress(opaque,sent);}
    }
    if(!r)r=nfs_fsync(n,h);
    int close=nfs_close(n,h);if(!r&&close)r=close;
    fclose(f);return r;
}
/* A mounted libnfs context is never used concurrently. The Swift transport
 * owns a bounded pool keyed by immutable endpoint/export/uid/gid. Keep the
 * stateless ABI below for diagnostics and older independent test runners. */
typedef struct { struct nfs_context *ctx; int trace; } cd_nfs_session;
__attribute__((visibility("default")))
int32_t cd_nfs_session_open(const char *host,const char *export_path,int32_t version,int32_t port,int32_t mount_port,
                            uint32_t uid,uint32_t gid,void *opaque,cd_nfs_cancel cancel,void **out) {
    if(!out||!host||!export_path)return -EINVAL;
    *out=NULL;
    if(cancel&&cancel(opaque))return -ECANCELED;
    struct nfs_context *n=nfs_init_context();if(!n)return -ENOMEM;
    nfs_set_timeout(n,8000);nfs_set_autoreconnect(n,0);nfs_set_dircache(n,0);
    nfs_set_uid(n,uid);nfs_set_gid(n,gid);
    if(port>0)nfs_set_nfsport(n,port);
    if(mount_port>0)nfs_set_mountport(n,mount_port);
    const char *traceEnv=getenv("CD_TEST_NFS_TRACE");
    int trace=traceEnv&&!strcmp(traceEnv,"1")&&(!strcmp(host,"127.0.0.1")||!strcmp(host,"::1"));
    const char *stage="set_version";
    int r=nfs_set_version(n,version);
    if(!r){stage="mount";r=nfs_mount(n,host,export_path);}
    if(r){
        if(trace)fprintf(stderr,"NFS_FIXTURE_TRACE op=-1 stage=%s rc=%d path=/ detail=%s\n",stage,r,nfs_get_error(n)?nfs_get_error(n):"");
        nfs_destroy_context(n);return r;
    }
    cd_nfs_session *session=calloc(1,sizeof(*session));
    if(!session){nfs_destroy_context(n);return -ENOMEM;}
    session->ctx=n;session->trace=trace;*out=session;
    return 0;
}
__attribute__((visibility("default")))
void cd_nfs_session_close(void *opaque_session,int32_t graceful) {
    cd_nfs_session *session=opaque_session;if(!session)return;
    if(graceful)nfs_umount(session->ctx);
    nfs_destroy_context(session->ctx);free(session);
}
__attribute__((visibility("default")))
int32_t cd_nfs_session_execute_progress(void *opaque_session,int32_t op,const char *path,const char *other,
                    const char *local,int64_t maximum,void *opaque,cd_nfs_cancel cancel,
                    cd_nfs_progress progress,int32_t *dispatched) {
    if(!dispatched||!opaque_session)return -EINVAL;
    *dispatched=0;
    cd_nfs_session *session=opaque_session;struct nfs_context *n=session->ctx;
    const char *stage="cancel";int r=0;
    if(cancel&&cancel(opaque))r=-ECANCELED;
    if(!r){stage="parent";r=validate_parent(n,path);}
    if(!r&&cancel&&cancel(opaque)){stage="cancel";r=-ECANCELED;}
    // The caller may reconnect after a transport failure in parent validation
    // only. Once entering the operation, even a failed/missing response is
    // conservatively dispatched; no automatic mutation replay is allowed.
    if(!r){stage="operation";*dispatched=1;}
    if(!r) switch(op){
        case CD_NFS_LIST:r=listing(n,path,local,maximum,opaque,cancel);break;
        case CD_NFS_READ:r=read_remote(n,path,local,maximum,opaque,cancel);break;
        case CD_NFS_READ_RANGE:r=read_range(n,path,local,other,maximum,opaque,cancel);break;
        case CD_NFS_WRITE:r=write_remote(n,path,local,opaque,cancel,progress);break;
        case CD_NFS_MKDIR:r=nfs_mkdir2(n,path,0700);break;
        case CD_NFS_RMDIR:r=nfs_rmdir(n,path);break;
        case CD_NFS_UNLINK:{struct nfs_stat_64 s;r=checked_stat(n,path,&s);if(!r&&S_ISREG(s.nfs_mode))r=nfs_unlink(n,path);else if(!r)r=-EINVAL;break;}
        case CD_NFS_RENAME:{struct nfs_stat_64 s;r=checked_stat(n,path,&s);if(!r)r=validate_parent(n,other);if(!r)r=nfs_rename(n,path,other);break;}
        default:r=-EINVAL;
    }
    if(session->trace && (r || op==CD_NFS_MKDIR || op==CD_NFS_UNLINK || op==CD_NFS_RMDIR || op==CD_NFS_RENAME)){
        const char *detail=nfs_get_error(n);
        fprintf(stderr,"NFS_FIXTURE_TRACE op=%d stage=%s rc=%d path=%s detail=%s\n",op,stage,r,path?path:"",r&&detail?detail:"");
    }
    return r;
}
__attribute__((visibility("default")))
int32_t cd_nfs_execute_progress(const char *host,const char *export_path,int32_t version,int32_t port,int32_t mount_port,
                       uint32_t uid,uint32_t gid,int32_t op,const char *path,const char *other,const char *local,int64_t maximum,void *opaque,cd_nfs_cancel cancel,cd_nfs_progress progress) {
    void *session=NULL;int32_t dispatched=0;
    int r=cd_nfs_session_open(host,export_path,version,port,mount_port,uid,gid,opaque,cancel,&session);
    if(!r){r=cd_nfs_session_execute_progress(session,op,path,other,local,maximum,opaque,cancel,progress,&dispatched);cd_nfs_session_close(session,1);}
    return r;
}

__attribute__((visibility("default")))
int32_t cd_nfs_execute(const char *host,const char *export_path,int32_t version,int32_t port,int32_t mount_port,uint32_t uid,uint32_t gid,int32_t op,const char *path,const char *other,const char *local,int64_t maximum,void *opaque,cd_nfs_cancel cancel) {
    return cd_nfs_execute_progress(host,export_path,version,port,mount_port,uid,gid,op,path,other,local,maximum,opaque,cancel,NULL);
}
