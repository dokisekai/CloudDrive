#include "CloudDriveCurl.h"
#include <curl/curl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <limits.h>
#include <inttypes.h>
#include <fcntl.h>
#include <unistd.h>

struct CDTransferControl { atomic_bool cancelled; void *progress_context; CDUploadProgress upload_progress; };
static pthread_once_t global_once = PTHREAD_ONCE_INIT;
static CURLcode init_result;
static void initialize_curl(void) { init_result = curl_global_init(CURL_GLOBAL_DEFAULT); }
CDTransferControl *cd_curl_control_create(void) {
    CDTransferControl *control = calloc(1, sizeof(*control));
    if (control) atomic_init(&control->cancelled, false);
    return control;
}
void cd_curl_control_cancel(CDTransferControl *c) { if(c) atomic_store(&c->cancelled, true); }
void cd_curl_control_free(CDTransferControl *c) { free(c); }
void cd_curl_control_set_upload_progress(CDTransferControl *c, void *opaque, CDUploadProgress callback) {
    if(c) { c->progress_context = opaque; c->upload_progress = callback; }
}
static int progress(void *opaque, curl_off_t dlt, curl_off_t dln, curl_off_t ult, curl_off_t uln) {
    (void)dlt; (void)dln; (void)ult;
    CDTransferControl *control = opaque;
    if (control && atomic_load(&control->cancelled)) return 1;
    if (control && control->upload_progress && uln > 0) control->upload_progress(control->progress_context, (int64_t)uln);
    return 0;
}
typedef struct { FILE *file; int64_t count; int64_t maximum; } Writer;
static size_t write_bytes(char *ptr, size_t size, size_t nmemb, void *opaque) {
    Writer *w = opaque;
    if (size && nmemb > SIZE_MAX / size) return 0;
    size_t n = size * nmemb;
    if (n > INT64_MAX || w->count > INT64_MAX - (int64_t)n) return 0;
    if (w->maximum >= 0 && w->count + (int64_t)n > w->maximum) return 0;
    if (w->file && fwrite(ptr, 1, n, w->file) != n) return 0;
    w->count += (int64_t)n;
    return n;
}
const char *cd_curl_error(int code) { return curl_easy_strerror((CURLcode)code); }

static CDFTPResult perform(const char *url, const char *username, const char *password,
                           const char *local_file, const char *command1, const char *command2,
                           const char *ca_file, int operation, int require_tls,
                           int64_t maximum_bytes, int64_t offset, int64_t length, CDTransferControl *control) {
    const bool ranged = length >= 0;
    CDFTPResult result = { CURLE_FAILED_INIT, 0, 0 };
    pthread_once(&global_once, initialize_curl);
    if (init_result != CURLE_OK || !url || !control || operation < 0 || operation > 3) return result;
    if (ranged && (operation != 0 || !local_file || length <= 0 || offset < 0 ||
                   offset > INT64_MAX - (length - 1))) {
        result.code = CURLE_BAD_FUNCTION_ARGUMENT; return result;
    }
    CURL *c = curl_easy_init();
    if (!c) return result;
    FILE *file = NULL;
    bool owns_range_file = false;
    char range[64];
    struct curl_slist *commands = NULL;
    Writer writer = { NULL, 0, maximum_bytes };
    struct stat st;
#define OPT(key, val) do { CURLcode e = curl_easy_setopt(c, key, val); if (e != CURLE_OK) { result.code = e; goto done; } } while (0)
    OPT(CURLOPT_URL, url);
    OPT(CURLOPT_USERNAME, username ? username : "");
    OPT(CURLOPT_PASSWORD, password ? password : "");
    OPT(CURLOPT_PROTOCOLS, (long)(CURLPROTO_FTP | CURLPROTO_FTPS));
    OPT(CURLOPT_FOLLOWLOCATION, 0L);
    OPT(CURLOPT_PROXY, ""); // NAS traffic must not silently use an HTTP/global proxy.
    OPT(CURLOPT_NOSIGNAL, 1L);
    OPT(CURLOPT_CONNECTTIMEOUT, 10L);
    OPT(CURLOPT_TIMEOUT, operation == 0 || operation == 1 ? 86400L : 180L);
    OPT(CURLOPT_LOW_SPEED_LIMIT, 1L);
    OPT(CURLOPT_LOW_SPEED_TIME, 25L);
    OPT(CURLOPT_FTP_SKIP_PASV_IP, 1L);
    OPT(CURLOPT_FTP_USE_EPSV, 1L);
    OPT(CURLOPT_TRANSFERTEXT, 0L);
    OPT(CURLOPT_USE_SSL, require_tls ? (long)CURLUSESSL_ALL : (long)CURLUSESSL_NONE);
    OPT(CURLOPT_SSL_VERIFYPEER, 1L);
    OPT(CURLOPT_SSL_VERIFYHOST, 2L);
    if (ca_file && *ca_file) OPT(CURLOPT_CAINFO, ca_file);
    OPT(CURLOPT_NOPROGRESS, 0L);
    OPT(CURLOPT_XFERINFOFUNCTION, progress);
    OPT(CURLOPT_XFERINFODATA, control);
    OPT(CURLOPT_WRITEFUNCTION, write_bytes);
    OPT(CURLOPT_WRITEDATA, &writer);
    if (operation == 1) {
        if (!local_file || stat(local_file, &st) != 0 || !S_ISREG(st.st_mode) || !(file = fopen(local_file,"rb"))) {
            result.code = CURLE_READ_ERROR; goto done;
        }
        OPT(CURLOPT_UPLOAD, 1L);
        OPT(CURLOPT_READDATA, file);
        OPT(CURLOPT_INFILESIZE_LARGE, (curl_off_t)st.st_size);
    } else if (operation == 0 || operation == 2) {
        if (ranged) {
            // The caller supplies a unique stage. Never truncate an existing
            // destination or follow a symlink even if misused by a future caller.
            int fd = open(local_file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
            if (fd < 0) { result.code = CURLE_WRITE_ERROR; goto done; }
            owns_range_file = true;
            if (!(file = fdopen(fd, "wb"))) {
                close(fd); result.code = CURLE_WRITE_ERROR; goto done;
            }
            // libcurl emits REST <offset> and enforces the range's end.
            // Do not set MAXFILESIZE: FTP SIZE describes the entire source.
            snprintf(range, sizeof(range), "%" PRId64 "-%" PRId64, offset, offset + (length - 1));
            OPT(CURLOPT_RANGE, range);
        } else if (!local_file || !(file = fopen(local_file, "wb"))) {
            result.code = CURLE_WRITE_ERROR; goto done;
        }
        writer.file = file;
        if (operation == 2) OPT(CURLOPT_CUSTOMREQUEST, "MLSD");
        if (!ranged && maximum_bytes >= 0) OPT(CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)maximum_bytes);
    } else {
        if (!command1 || !*command1 || !(commands = curl_slist_append(NULL, command1))) { result.code = CURLE_BAD_FUNCTION_ARGUMENT; goto done; }
        if (command2 && *command2) {
            struct curl_slist *more = curl_slist_append(commands, command2);
            if (!more) { result.code = CURLE_OUT_OF_MEMORY; goto done; }
            commands = more;
        }
        OPT(CURLOPT_QUOTE, commands);
        OPT(CURLOPT_NOBODY, 1L);
    }
    result.code = curl_easy_perform(c);
    curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &result.response);
    result.bytes = writer.count;
    // Never accept a short response as a successful range, even if a server
    // closes the data connection cleanly. Final whole-file hash is enforced
    // by the abstraction layer, not inferred from FTP metadata.
    if (ranged && result.code == CURLE_OK && writer.count != length)
        result.code = CURLE_PARTIAL_FILE;
    if (atomic_load(&control->cancelled)) result.code = CURLE_ABORTED_BY_CALLBACK;
done:
    if (file && fclose(file) != 0 && result.code == CURLE_OK) result.code = CURLE_WRITE_ERROR;
    if (owns_range_file && result.code != CURLE_OK) unlink(local_file);
    if (commands) curl_slist_free_all(commands);
    curl_easy_cleanup(c);
    return result;
#undef OPT
}

CDFTPResult cd_ftp_perform(const char *url, const char *username, const char *password,
                           const char *local_file, const char *command1, const char *command2,
                           const char *ca_file, int operation, int require_tls,
                           int64_t maximum_bytes, CDTransferControl *control) {
    return perform(url, username, password, local_file, command1, command2, ca_file,
                   operation, require_tls, maximum_bytes, 0, -1, control);
}

CDFTPResult cd_ftp_read_range(const char *url, const char *username, const char *password,
                             const char *local_file, const char *ca_file, int require_tls,
                             int64_t offset, int64_t length, CDTransferControl *control) {
    if (length <= 0) {
        CDFTPResult invalid = { CURLE_BAD_FUNCTION_ARGUMENT, 0, 0 };
        return invalid;
    }
    return perform(url, username, password, local_file, NULL, NULL, ca_file,
                   0, require_tls, length, offset, length, control);
}

int cd_ftp_rest_unsupported(CDFTPResult result) {
    // Do not misclassify 530 authentication, 550 missing/denied, 554 stale
    // offset, transient 4xx or network failures as unsupported REST.
    return result.code == CURLE_FTP_COULDNT_USE_REST &&
           (result.response == 500 || result.response == 501 ||
            result.response == 502 || result.response == 504);
}
