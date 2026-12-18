#ifndef DSH_REMOTE_GIT_BRIDGE_H
#define DSH_REMOTE_GIT_BRIDGE_H

typedef struct dsh_git_transfer dsh_git_transfer;

typedef enum dsh_git_stop_reason {
    DSH_GIT_STOP_NONE = 0,
    DSH_GIT_STOP_CANCELLED,
    DSH_GIT_STOP_TIMEOUT,
    DSH_GIT_STOP_LIMIT,
    DSH_GIT_STOP_UNSUPPORTED_TREE,
    DSH_GIT_STOP_REMOTE_CHANGED,
    DSH_GIT_STOP_REMOTE_REJECTED
} dsh_git_stop_reason;

typedef struct dsh_git_fetch_result {
    char commit[41];
    /* Keep the Swift-imported header independent of C SDK modules. */
    unsigned long long received_bytes;
    dsh_git_stop_reason reason;
} dsh_git_fetch_result;

typedef struct dsh_git_push_result {
    unsigned long long sent_bytes;
    dsh_git_stop_reason reason;
    int body_started;
    int acknowledged;
} dsh_git_push_result;

dsh_git_transfer *dsh_git_transfer_create(void);
void dsh_git_transfer_cancel(dsh_git_transfer *transfer);
void dsh_git_transfer_free(dsh_git_transfer *transfer);
int dsh_git_fetch_approved_https(dsh_git_fetch_result *result, dsh_git_transfer *transfer,
                                 const char *url, const char *host, int port, const char *path,
                                 const char *username, const char *secret, const char *branch, int checkout,
                                 const char *scratch_repository);
int dsh_git_push_approved_https(dsh_git_push_result *result, dsh_git_transfer *transfer,
                                const char *url, const char *host, int port, const char *path,
                                const char *username, const char *secret, const char *branch,
                                const char *expected_old, const char *commit, const char *scratch_repository);

#endif
