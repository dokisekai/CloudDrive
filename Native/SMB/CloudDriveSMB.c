/* Direct SMB2/3 transport. Uses pinned libsmb2 (LGPL); no macOS mount or shell. */
#include <stdint.h>
#include <stddef.h>
#include <time.h>
#include <smb2/smb2.h>
#include <smb2/libsmb2.h>
#include <smb2/smb2-errors.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef int32_t (*cd_smb_cancel)(void*);
typedef void (*cd_smb_progress)(void*, int64_t);
enum { CD_SMB_LIST, CD_SMB_READ, CD_SMB_WRITE, CD_SMB_MKDIR, CD_SMB_RMDIR, CD_SMB_UNLINK, CD_SMB_RENAME, CD_SMB_READ_RANGE };
static const char *smb_path(const char *p){return p&&p[0]=='/'?p+1:p;}
static int err(struct smb2_context *c){int e=nterror_to_errno((uint32_t)smb2_get_nterror(c));return e>0?-e:-EIO;}
static int safe_type(const struct smb2_stat_64 *s) {
    return (s->smb2_type==SMB2_TYPE_FILE||s->smb2_type==SMB2_TYPE_DIRECTORY) && !(s->smb2_attributes & SMB2_FILE_ATTRIBUTE_REPARSE_POINT);
}
static int stat_safe(struct smb2_context *c,const char *path,struct smb2_stat_64 *s){
    int r=smb2_stat(c,smb_path(path),s); if(r)return r; return safe_type(s)?0:-EACCES;
}
static int validate_parent(struct smb2_context *c,const char *path){
    if(!path||path[0]!='/'||strlen(path)>4096)return -EINVAL;
    char b[4097];strcpy(b,path);struct smb2_stat_64 s;
    for(char*p=b+1;*p;p++)if(*p=='/'){*p=0;int r=stat_safe(c,b,&s);*p='/';if(r)return r;if(s.smb2_type!=SMB2_TYPE_DIRECTORY)return -ENOTDIR;}
    return 0;
}
static int same(const struct smb2_stat_64*a,const struct smb2_stat_64*b){
    return a->smb2_ino==b->smb2_ino && a->smb2_size==b->smb2_size &&
           a->smb2_mtime==b->smb2_mtime && a->smb2_mtime_nsec==b->smb2_mtime_nsec &&
           a->smb2_ctime==b->smb2_ctime && a->smb2_ctime_nsec==b->smb2_ctime_nsec;
}
static int list(struct smb2_context*c,const char*path,const char*local,int64_t maximum,void*opaque,cd_smb_cancel cancel){
    struct smb2_stat_64 a; int r=stat_safe(c,path,&a); if(r)return r;if(a.smb2_type!=SMB2_TYPE_DIRECTORY)return -ENOTDIR;
    struct smb2dir*d=smb2_opendir(c,smb_path(path));if(!d)return err(c);
    FILE*f=fopen(local,"wbx");if(!f){smb2_closedir(c,d);return -errno;}
    struct smb2dirent*e;int64_t written=0;
    while((e=smb2_readdir(c,d))){
        if(cancel&&cancel(opaque)){r=-ECANCELED;break;}
        if(!strcmp(e->name,".")||!strcmp(e->name,".."))continue;
        size_t len=strlen(e->name);if(!len||len>1024||strchr(e->name,'/')||strchr(e->name,'\\')){r=-EINVAL;break;}
        if(!safe_type(&e->st)){r=-EACCES;break;}
        char type=e->st.smb2_type==SMB2_TYPE_DIRECTORY?'D':'F';
        written+=(int64_t)(2*len+40);if(maximum>=0&&written>maximum){r=-EFBIG;break;}
        if(fprintf(f,"%c\t%llu\t",type,(unsigned long long)(type=='D'?0:e->st.smb2_size))<0){r=-EIO;break;}
        for(size_t i=0;i<len;i++)if(fprintf(f,"%02x",(unsigned char)e->name[i])<0){r=-EIO;break;}
        if(r||fputc('\n',f)==EOF){r=-EIO;break;}
    }
    smb2_closedir(c,d);if(fclose(f)&&!r)r=-EIO;return r;
}
static int read_file(struct smb2_context*c,const char*path,const char*local,int64_t maximum,void*opaque,cd_smb_cancel cancel){
    struct smb2_stat_64 a,b;int r=stat_safe(c,path,&a);if(r)return r;if(a.smb2_type!=SMB2_TYPE_FILE)return -EINVAL;
    if(maximum>=0&&a.smb2_size>(uint64_t)maximum)return -EFBIG;
    struct smb2fh*h=smb2_open(c,smb_path(path),O_RDONLY|O_NOFOLLOW);if(!h)return err(c);
    FILE*f=fopen(local,"wbx");if(!f){smb2_close(c,h);return -errno;}
    r=smb2_fstat(c,h,&b);if(!r&&(!safe_type(&b)||!same(&a,&b)))r=-ESTALE;
    uint8_t buf[65536];uint64_t total=0;
    while(!r){if(cancel&&cancel(opaque)){r=-ECANCELED;break;}int got=smb2_read(c,h,buf,sizeof(buf));if(got<0){r=got;break;}if(!got)break;
        total+=(uint64_t)got;if(maximum>=0&&total>(uint64_t)maximum){r=-EFBIG;break;}
        if(fwrite(buf,1,got,f)!=(size_t)got){r=-EIO;break;}}
    if(!r){r=smb2_fstat(c,h,&b);if(!r&&(!same(&a,&b)||total!=a.smb2_size))r=-ESTALE;}
    if(!r){r=stat_safe(c,path,&b);if(!r&&!same(&a,&b))r=-ESTALE;}
    int close=smb2_close(c,h);if(!r&&close)r=close;if(fclose(f)&&!r)r=-EIO;return r;
}
/* Operation 7 extends the existing ABI: other = remote offset, maximum = exact length. */
static int read_range(struct smb2_context*c,const char*path,const char*local,const char*offset,int64_t length,void*opaque,cd_smb_cancel cancel){
    if(!offset||!*offset||length<=0||length>32*1024*1024)return -EINVAL;
    for(const char*p=offset;*p;p++)if(*p<'0'||*p>'9')return -EINVAL;
    errno=0;uint64_t start=strtoull(offset,NULL,10);
    if(errno==ERANGE||start>(uint64_t)INT64_MAX-(uint64_t)length)return -EINVAL;
    struct smb2_stat_64 a,b;int r=stat_safe(c,path,&a);if(r)return r;
    if(a.smb2_type!=SMB2_TYPE_FILE)return -EINVAL;
    if(start+(uint64_t)length>a.smb2_size)return -ESTALE;
    if(cancel&&cancel(opaque))return -ECANCELED;
    struct smb2fh*h=smb2_open(c,smb_path(path),O_RDONLY|O_NOFOLLOW);if(!h)return err(c);
    int fd=open(local,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);if(fd<0){r=-errno;smb2_close(c,h);return r;}
    FILE*f=fdopen(fd,"wb");if(!f){r=-errno;close(fd);unlink(local);smb2_close(c,h);return r;}
    r=smb2_fstat(c,h,&b);if(!r&&(!safe_type(&b)||!same(&a,&b)))r=-ESTALE;
    uint8_t buf[65536];uint64_t total=0;
    while(!r&&total<(uint64_t)length){
        if(cancel&&cancel(opaque)){r=-ECANCELED;break;}
        uint64_t remaining=(uint64_t)length-total;uint32_t count=remaining<sizeof(buf)?(uint32_t)remaining:(uint32_t)sizeof(buf);
        uint32_t limit=smb2_get_max_read_size(c);if(limit<count)count=limit;if(!count){r=-EIO;break;}
        int got=smb2_pread(c,h,buf,count,start+total);if(got<=0){r=got<0?got:-ESTALE;break;}
        if((uint32_t)got>count||fwrite(buf,1,(size_t)got,f)!=(size_t)got){r=-EIO;break;}
        total+=(uint64_t)got;
    }
    if(!r&&cancel&&cancel(opaque))r=-ECANCELED;
    if(!r){r=smb2_fstat(c,h,&b);if(!r&&(!safe_type(&b)||!same(&a,&b)||total!=(uint64_t)length))r=-ESTALE;}
    if(!r){r=stat_safe(c,path,&b);if(!r&&!same(&a,&b))r=-ESTALE;}
    int result=smb2_close(c,h);if(!r&&result)r=result;
    if(fclose(f)&&!r)r=-EIO;if(!r&&cancel&&cancel(opaque))r=-ECANCELED;
    if(r)unlink(local);return r;
}
static int write_file(struct smb2_context*c,const char*path,const char*local,void*opaque,cd_smb_cancel cancel,cd_smb_progress progress){
    FILE*f=fopen(local,"rb");if(!f)return -errno;
    struct smb2fh*h=smb2_open(c,smb_path(path),O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW);if(!h){fclose(f);return err(c);}
    int r=0;uint8_t buf[65536];int64_t sent=0;
    while(!r){if(cancel&&cancel(opaque)){r=-ECANCELED;break;}size_t got=fread(buf,1,sizeof(buf),f);if(!got){if(ferror(f))r=-EIO;break;}
        size_t off=0;while(off<got){int w=smb2_write(c,h,buf+off,(uint32_t)(got-off));if(w<=0){r=w<0?w:-EIO;break;}off+=(size_t)w;sent+=w;if(progress)progress(opaque,sent);}}
    if(!r)r=smb2_fsync(c,h);
    int close=smb2_close(c,h);if(!r&&close)r=close;fclose(f);return r;
}
__attribute__((visibility("default")))
int32_t cd_smb_execute_progress(const char*host,int32_t port,const char*share,const char*user,const char*password,const char*domain,
                       int32_t op,const char*path,const char*other,const char*local,int64_t maximum,void*opaque,cd_smb_cancel cancel,cd_smb_progress progress){
    if(!host||!share||!user||!password||port<1||port>65535)return -EINVAL;
    struct smb2_context*c=smb2_init_context();if(!c)return -ENOMEM;
    char server[1024];if(strchr(host,':'))snprintf(server,sizeof(server),"[%s]:%d",host,port);else snprintf(server,sizeof(server),"%s:%d",host,port);
    smb2_set_timeout(c,8);
    smb2_set_security_mode(c,SMB2_NEGOTIATE_SIGNING_ENABLED|SMB2_NEGOTIATE_SIGNING_REQUIRED);
    smb2_set_sign(c,1);smb2_set_authentication(c,SMB2_SEC_NTLMSSP);
    smb2_set_user(c,user);smb2_set_password(c,password);
    if(domain&&*domain)smb2_set_domain(c,domain);
    int r=smb2_connect_share(c,server,share,user);
    if(r){uint32_t status=(uint32_t)smb2_get_nterror(c);smb2_destroy_context(c);return status==SMB2_STATUS_LOGON_FAILURE?-10001:r;}
    if(cancel&&cancel(opaque))r=-ECANCELED;
    if(!r)r=validate_parent(c,path);
    if(!r)switch(op){
        case CD_SMB_LIST:r=list(c,path,local,maximum,opaque,cancel);break;
        case CD_SMB_READ:r=read_file(c,path,local,maximum,opaque,cancel);break;
        case CD_SMB_READ_RANGE:r=read_range(c,path,local,other,maximum,opaque,cancel);break;
        case CD_SMB_WRITE:r=write_file(c,path,local,opaque,cancel,progress);break;
        case CD_SMB_MKDIR:r=smb2_mkdir(c,smb_path(path));break;
        case CD_SMB_RMDIR:r=smb2_rmdir(c,smb_path(path));break;
        case CD_SMB_UNLINK:{struct smb2_stat_64 s;r=stat_safe(c,path,&s);if(!r&&s.smb2_type==SMB2_TYPE_FILE)r=smb2_unlink(c,smb_path(path));else if(!r)r=-EINVAL;break;}
        case CD_SMB_RENAME:{struct smb2_stat_64 s;r=stat_safe(c,path,&s);if(!r)r=validate_parent(c,other);if(!r)r=smb2_rename_mode(c,smb_path(path),smb_path(other),maximum==1);break;}
        default:r=-EINVAL;
    }
    smb2_disconnect_share(c);smb2_destroy_context(c);return r;
}

__attribute__((visibility("default")))
int32_t cd_smb_execute(const char*host,int32_t port,const char*share,const char*user,const char*password,const char*domain,int32_t op,const char*path,const char*other,const char*local,int64_t maximum,void*opaque,cd_smb_cancel cancel) {
    return cd_smb_execute_progress(host,port,share,user,password,domain,op,path,other,local,maximum,opaque,cancel,NULL);
}
