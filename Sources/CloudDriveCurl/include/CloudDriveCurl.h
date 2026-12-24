#ifndef CLOUDDRIVE_CURL_H
#define CLOUDDRIVE_CURL_H
#include <stdint.h>
typedef struct CDTransferControl CDTransferControl;
typedef struct {
    int code;
    long response;
    int64_t bytes;
} CDFTPResult;
CDTransferControl *cd_curl_control_create(void);
void cd_curl_control_cancel(CDTransferControl *control);
void cd_curl_control_free(CDTransferControl *control);
typedef void (*CDUploadProgress)(void *opaque, int64_t sent);
void cd_curl_control_set_upload_progress(CDTransferControl *control, void *opaque, CDUploadProgress callback);
// 0 download, 1 upload, 2 MLSD, 3 command-only.
CDFTPResult cd_ftp_perform(const char *url, const char *username, const char *password,
                           const char *local_file, const char *command1, const char *command2,
                           const char *ca_file, int operation, int require_tls,
                           int64_t maximum_bytes, CDTransferControl *control);
// Exact binary range [offset, offset + length). The destination must not exist.
// Intentionally terminates the data stream after length bytes; removes its own
// incomplete staging file on any failure.
CDFTPResult cd_ftp_read_range(const char *url, const char *username, const char *password,
                             const char *local_file, const char *ca_file, int require_tls,
                             int64_t offset, int64_t length, CDTransferControl *control);
int cd_ftp_rest_unsupported(CDFTPResult result);
const char *cd_curl_error(int code);
#endif
