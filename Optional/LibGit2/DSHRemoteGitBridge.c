#include "DSHRemoteGitBridge.h"

#include <git2.h>
#include <git2/sys/errors.h>
#include <git2/sys/repository.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>

#define DSH_GIT_TRANSFER_BYTES (24 * 1024 * 1024)
#define DSH_GIT_TRANSFER_OBJECTS 8000
#define DSH_GIT_TRANSFER_MILLISECONDS 25000
#define DSH_GIT_CHECKOUT_BYTES (16 * 1024 * 1024)
#define DSH_GIT_CHECKOUT_ENTRIES 700
#define DSH_GIT_CHECKOUT_PATH_BYTES 512

_Static_assert(sizeof(unsigned long long) == sizeof(uint64_t), "Swift expects a 64-bit byte count");

struct dsh_git_transfer {
    atomic_bool cancelled;
    uint64_t deadline;
    uint64_t received_bytes;
    dsh_git_stop_reason reason;
    const char *host;
    char port[6];
    const char *path;
    const char *url;
    const char *username;
    const char *secret;
    bool credentials_given;
    const char *push_ref;
    const char *push_commit;
    git_oid push_old;
    git_oid push_new;
    uint64_t sent_bytes;
    bool push_negotiated;
    bool push_body_started;
    bool push_acknowledged;
};

static _Thread_local dsh_git_transfer *approved_transfer;

static uint64_t monotonic_milliseconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
}

dsh_git_transfer *dsh_git_transfer_create(void)
{
    dsh_git_transfer *transfer = calloc(1, sizeof(*transfer));
    if (transfer)
        atomic_init(&transfer->cancelled, false);
    return transfer;
}

void dsh_git_transfer_cancel(dsh_git_transfer *transfer)
{
    atomic_store_explicit(&transfer->cancelled, true, memory_order_relaxed);
}

void dsh_git_transfer_free(dsh_git_transfer *transfer)
{
    free(transfer);
}

/* Called by the patched HTTP transport before connecting and around bounded reads. */
int dsh_git_http_guard(size_t bytes)
{
    dsh_git_transfer *transfer = approved_transfer;
    if (!transfer)
        goto rejected;

    if (atomic_load_explicit(&transfer->cancelled, memory_order_relaxed))
        transfer->reason = DSH_GIT_STOP_CANCELLED;
    else if (monotonic_milliseconds() >= transfer->deadline)
        transfer->reason = DSH_GIT_STOP_TIMEOUT;
    else if (bytes > DSH_GIT_TRANSFER_BYTES - transfer->received_bytes)
        transfer->reason = DSH_GIT_STOP_LIMIT;

    if (transfer->reason != DSH_GIT_STOP_NONE)
        goto rejected;

    transfer->received_bytes += bytes;
    return 0;

rejected:
    git_error_set_str(GIT_ERROR_CALLBACK, "workspace Git transfer stopped by host policy");
    return GIT_EUSER;
}

/* Bound each socket wait by both its idle timeout and the remaining operation time. */
int dsh_git_wait_milliseconds(int idle_timeout)
{
    uint64_t now;
    uint64_t remaining;
    if (dsh_git_http_guard(0) < 0)
        return -1;
    now = monotonic_milliseconds();
    if (now >= approved_transfer->deadline) {
        approved_transfer->reason = DSH_GIT_STOP_TIMEOUT;
        return -1;
    }
    remaining = approved_transfer->deadline - now;
    return idle_timeout <= 0 || remaining < (uint64_t)idle_timeout ? (int)remaining : idle_timeout;
}

static int progress(const git_indexer_progress *stats, void *payload)
{
    dsh_git_transfer *transfer = payload;
    if (stats->total_objects > DSH_GIT_TRANSFER_OBJECTS)
        transfer->reason = DSH_GIT_STOP_LIMIT;
    return dsh_git_http_guard(0);
}

/* Gate the finished request before any transport can attach its authentication. */
int dsh_git_http_request_guard(const char *scheme, const char *host, const char *port,
                              const char *path, const char *query, int advertisement)
{
    int status = dsh_git_http_guard(0);
    if (status < 0)
        return status;
    const dsh_git_transfer *transfer = approved_transfer;
    size_t prefix = strlen(transfer->path);
    if (scheme && strcmp(scheme, "https") == 0 && host && strcasecmp(host, transfer->host) == 0 &&
        port && strcmp(port, transfer->port) == 0 && path && strncmp(path, transfer->path, prefix) == 0) {
        const char *suffix = path + prefix;
        const char *service = transfer->push_ref ? "service=git-receive-pack" : "service=git-upload-pack";
        const char *post = transfer->push_ref ? "/git-receive-pack" : "/git-upload-pack";
        if (advertisement == 1 && strcmp(suffix, "/info/refs") == 0 && query && strcmp(query, service) == 0)
            return 0;
        if (advertisement == 0 && strcmp(suffix, post) == 0 && !query &&
            (!transfer->push_ref || transfer->push_negotiated))
            return 0;
    }
    git_error_set_str(GIT_ERROR_CALLBACK, "HTTP request is outside the approved Git repository");
    return GIT_EUSER;
}

/* Count only scoped receive-pack writes, before handing bytes to the socket. */
int dsh_git_http_body_guard(size_t bytes)
{
    int status = dsh_git_http_guard(0);
    if (status < 0)
        return status;
    dsh_git_transfer *transfer = approved_transfer;
    if (!transfer->push_ref)
        return 0;
    if (bytes > DSH_GIT_TRANSFER_BYTES - transfer->sent_bytes) {
        transfer->reason = DSH_GIT_STOP_LIMIT;
        return GIT_EUSER;
    }
    if (bytes > 0)
        transfer->push_body_started = true;
    transfer->sent_bytes += bytes;
    return 0;
}

static int approved_credentials(git_credential **out, const char *url, const char *name,
                                unsigned int types, void *payload)
{
    dsh_git_transfer *transfer = payload;
    if (dsh_git_http_guard(0) < 0)
        return GIT_EUSER;
    if (transfer != approved_transfer || !transfer->username || !transfer->secret || transfer->credentials_given ||
        !url || strcmp(transfer->url, url) != 0 || name || !(types & GIT_CREDENTIAL_USERPASS_PLAINTEXT))
        return GIT_EAUTH;
    transfer->credentials_given = true;
    return git_credential_userpass_plaintext_new(out, transfer->username, transfer->secret);
}

static int check_certificate(git_cert *cert, int valid, const char *host, void *payload)
{
    (void)cert;
    const dsh_git_transfer *transfer = payload;
    return valid && host && strcasecmp(host, transfer->host) == 0 ? 0 : GIT_ECERTIFICATE;
}

static void begin_transfer(dsh_git_transfer *transfer, const char *url, const char *host, int port,
                           const char *path, const char *username, const char *secret)
{
    transfer->deadline = monotonic_milliseconds() + DSH_GIT_TRANSFER_MILLISECONDS;
    transfer->host = host;
    snprintf(transfer->port, sizeof(transfer->port), "%d", port);
    transfer->path = path;
    transfer->url = url;
    transfer->username = username;
    transfer->secret = secret;
    approved_transfer = transfer;
}

static void end_transfer(dsh_git_transfer *transfer)
{
    approved_transfer = NULL;
    transfer->username = NULL;
    transfer->secret = NULL;
}

struct checkout_scan {
    git_odb *objects;
    dsh_git_transfer *transfer;
    size_t bytes;
    size_t entries;
};

static int scan_checkout_entry(const char *root, const git_tree_entry *entry, void *payload)
{
    struct checkout_scan *scan = payload;
    git_filemode_t mode = git_tree_entry_filemode_raw(entry);
    git_object_t type;
    size_t size;
    int status;

    if ((status = dsh_git_http_guard(0)) < 0)
        return status;
    if (++scan->entries > DSH_GIT_CHECKOUT_ENTRIES ||
        strlen(root) + strlen(git_tree_entry_name(entry)) > DSH_GIT_CHECKOUT_PATH_BYTES)
        goto limited;
    if (mode == GIT_FILEMODE_TREE)
        return 0;
    if (mode != GIT_FILEMODE_BLOB && mode != GIT_FILEMODE_BLOB_EXECUTABLE) {
        scan->transfer->reason = DSH_GIT_STOP_UNSUPPORTED_TREE;
        return GIT_EUSER;
    }
    status = git_odb_read_header(&size, &type, scan->objects, git_tree_entry_id(entry));
    if (status < 0)
        return status;
    if (type != GIT_OBJECT_BLOB)
        return GIT_EINVALIDSPEC;
    if (size > DSH_GIT_CHECKOUT_BYTES - scan->bytes)
        goto limited;
    scan->bytes += size;
    return 0;

limited:
    scan->transfer->reason = DSH_GIT_STOP_LIMIT;
    return GIT_EUSER;
}

static int check_checkout_progress(git_checkout_notify_t event, const char *path,
                                   const git_diff_file *baseline, const git_diff_file *target,
                                   const git_diff_file *working, void *payload)
{
    (void)event;
    (void)path;
    (void)baseline;
    (void)target;
    (void)working;
    (void)payload;
    return dsh_git_http_guard(0);
}

static int checkout_commit(git_repository *repository, git_commit *commit, dsh_git_transfer *transfer)
{
    struct checkout_scan scan = { .transfer = transfer };
    git_tree *tree = NULL;
    git_checkout_options options;
    int status;

    if ((status = git_commit_tree(&tree, commit)) < 0 ||
        (status = git_repository_odb(&scan.objects, repository)) < 0 ||
        (status = git_tree_walk(tree, GIT_TREEWALK_PRE, scan_checkout_entry, &scan)) < 0 ||
        (status = git_checkout_options_init(&options, GIT_CHECKOUT_OPTIONS_VERSION)) < 0)
        goto done;

    options.checkout_strategy = GIT_CHECKOUT_SAFE | GIT_CHECKOUT_RECREATE_MISSING;
    options.disable_filters = 1;
    options.dir_mode = 0700;
    options.file_open_flags = O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW;
    options.notify_flags = GIT_CHECKOUT_NOTIFY_ALL;
    options.notify_cb = check_checkout_progress;
    status = git_checkout_tree(repository, (const git_object *)tree, &options);

done:
    git_odb_free(scan.objects);
    git_tree_free(tree);
    return status;
}

int dsh_git_fetch_approved_https(dsh_git_fetch_result *result, dsh_git_transfer *transfer,
                                 const char *url, const char *host, int port, const char *path,
                                 const char *username, const char *secret, const char *branch, int checkout,
                                 const char *scratch_repository)
{
    git_repository *repo = NULL;
    git_config *config = NULL;
    git_remote *remote = NULL;
    git_commit *commit = NULL;
    git_oid oid;
    char ref[256], refspec[520];
    int status, valid;

    memset(result, 0, sizeof(*result));
    if (approved_transfer || strncmp(url, "https://", 8) != 0 || port < 1 || port > 65535 || !path || path[0] != '/' ||
        snprintf(ref, sizeof(ref), "refs/heads/%s", branch) >= (int)sizeof(ref) ||
        snprintf(refspec, sizeof(refspec), "%s:%s", ref, ref) >= (int)sizeof(refspec))
        return GIT_EINVALIDSPEC;

    if ((status = git_libgit2_init()) < 0)
        return status;
    status = git_reference_name_is_valid(&valid, ref);
    if (status < 0 || !valid) {
        status = GIT_EINVALIDSPEC;
        goto done;
    }

    git_repository_init_options init;
    if ((status = git_repository_init_options_init(&init, GIT_REPOSITORY_INIT_OPTIONS_VERSION)) < 0)
        goto done;
    init.flags = GIT_REPOSITORY_INIT_NO_REINIT | GIT_REPOSITORY_INIT_MKDIR;
    if (!checkout)
        init.flags |= GIT_REPOSITORY_INIT_BARE;
    init.mode = 0700;
    if ((status = git_repository_init_ext(&repo, scratch_repository, &init)) < 0 ||
        (status = git_config_new(&config)) < 0 ||
        (status = git_repository_set_config(repo, config)) < 0 ||
        (status = git_remote_create_anonymous(&remote, repo, url)) < 0)
        goto done;

    git_fetch_options options;
    if ((status = git_fetch_options_init(&options, GIT_FETCH_OPTIONS_VERSION)) < 0)
        goto done;
    options.callbacks.payload = transfer;
    options.callbacks.transfer_progress = progress;
    options.callbacks.certificate_check = check_certificate;
    options.callbacks.credentials = approved_credentials;
    options.follow_redirects = GIT_REMOTE_REDIRECT_NONE;
    options.proxy_opts.type = GIT_PROXY_NONE;
    options.download_tags = GIT_REMOTE_DOWNLOAD_TAGS_NONE;
    options.update_fetchhead = 0;
    options.depth = 1;

    char *refs[] = { refspec };
    git_strarray specs = { refs, 1 };
    begin_transfer(transfer, url, host, port, path, username, secret);
    if ((status = dsh_git_http_guard(0)) < 0 ||
        (status = git_remote_fetch(remote, &specs, &options, NULL)) < 0 ||
        (status = dsh_git_http_guard(0)) < 0 ||
        (status = git_reference_name_to_id(&oid, repo, ref)) < 0 ||
        (status = git_commit_lookup(&commit, repo, &oid)) < 0 ||
        (status = git_repository_set_head(repo, ref)) < 0 ||
        (checkout && (status = checkout_commit(repo, commit, transfer)) < 0))
        goto done;

    git_oid_tostr(result->commit, sizeof(result->commit), &oid);

done:
    end_transfer(transfer);
    result->reason = transfer->reason;
    result->received_bytes = transfer->received_bytes;
    git_commit_free(commit);
    git_remote_free(remote);
    git_config_free(config);
    git_repository_free(repo);
    git_libgit2_shutdown();
    return status;
}

static int push_pack_progress(int stage, unsigned int current, unsigned int total, void *payload)
{
    (void)stage;
    dsh_git_transfer *transfer = payload;
    if (current > DSH_GIT_TRANSFER_OBJECTS || total > DSH_GIT_TRANSFER_OBJECTS)
        transfer->reason = DSH_GIT_STOP_LIMIT;
    return dsh_git_http_guard(0);
}

static int negotiate_push(const git_push_update **updates, size_t len, void *payload)
{
    dsh_git_transfer *transfer = payload;
    if (dsh_git_http_guard(0) < 0)
        return GIT_EUSER;
    if (len != 1 || !updates[0] || !updates[0]->src_refname || !updates[0]->dst_refname ||
        strcmp(updates[0]->src_refname, transfer->push_commit) != 0 ||
        strcmp(updates[0]->dst_refname, transfer->push_ref) != 0 ||
        !git_oid_equal(&updates[0]->src, &transfer->push_old) ||
        !git_oid_equal(&updates[0]->dst, &transfer->push_new)) {
        transfer->reason = DSH_GIT_STOP_REMOTE_CHANGED;
        return GIT_EUSER;
    }
    transfer->push_negotiated = true;
    return 0;
}

static int push_reference_report(const char *refname, const char *status, void *payload)
{
    dsh_git_transfer *transfer = payload;
    if (!refname || strcmp(refname, transfer->push_ref) != 0)
        return GIT_EUSER;
    if (status) {
        transfer->reason = DSH_GIT_STOP_REMOTE_REJECTED;
        return GIT_EUSER;
    }
    transfer->push_acknowledged = true;
    return 0;
}

int dsh_git_push_approved_https(dsh_git_push_result *result, dsh_git_transfer *transfer,
                                const char *url, const char *host, int port, const char *path,
                                const char *username, const char *secret, const char *branch,
                                const char *expected_old, const char *commit, const char *scratch_repository)
{
    git_repository *repo = NULL;
    git_config *config = NULL;
    git_remote *remote = NULL;
    git_push_options options;
    char ref[256], refspec[320];
    int status, valid;

    memset(result, 0, sizeof(*result));
    if (approved_transfer || !username || !secret || strncmp(url, "https://", 8) != 0 ||
        port < 1 || port > 65535 || !path || path[0] != '/' ||
        strlen(expected_old) != 40 || strlen(commit) != 40 ||
        snprintf(ref, sizeof(ref), "refs/heads/%s", branch) >= (int)sizeof(ref) ||
        snprintf(refspec, sizeof(refspec), "%s:%s", commit, ref) >= (int)sizeof(refspec))
        return GIT_EINVALIDSPEC;
    if ((status = git_libgit2_init()) < 0)
        return status;
    if ((status = git_reference_name_is_valid(&valid, ref)) < 0 || !valid ||
        git_oid_fromstr(&transfer->push_old, expected_old) < 0 || git_oid_fromstr(&transfer->push_new, commit) < 0 ||
        git_oid_is_zero(&transfer->push_old) || git_oid_is_zero(&transfer->push_new)) {
        status = GIT_EINVALIDSPEC;
        goto done;
    }
    if ((status = git_repository_open_bare(&repo, scratch_repository)) < 0 ||
        (status = git_config_new(&config)) < 0 ||
        (status = git_repository_set_config(repo, config)) < 0)
        goto done;
    /* Establish a strict fast-forward locally before contacting the server. */
    if (git_graph_descendant_of(repo, &transfer->push_new, &transfer->push_old) != 1) {
        status = GIT_ENONFASTFORWARD;
        goto done;
    }
    if ((status = git_remote_create_anonymous(&remote, repo, url)) < 0 ||
        (status = git_push_options_init(&options, GIT_PUSH_OPTIONS_VERSION)) < 0)
        goto done;
    options.pb_parallelism = 1;
    options.callbacks.payload = transfer;
    options.callbacks.credentials = approved_credentials;
    options.callbacks.certificate_check = check_certificate;
    options.callbacks.pack_progress = push_pack_progress;
    options.callbacks.push_negotiation = negotiate_push;
    options.callbacks.push_update_reference = push_reference_report;
    options.proxy_opts.type = GIT_PROXY_NONE;
    options.follow_redirects = GIT_REMOTE_REDIRECT_NONE;
    transfer->push_ref = ref;
    transfer->push_commit = commit;

    char *refs[] = { refspec };
    git_strarray specs = { refs, 1 };
    begin_transfer(transfer, url, host, port, path, username, secret);
    if ((status = dsh_git_http_guard(0)) < 0)
        goto done;
    status = git_remote_upload(remote, &specs, &options);
    git_remote_disconnect(remote);

done:
    end_transfer(transfer);
    result->reason = transfer->reason;
    result->sent_bytes = transfer->sent_bytes;
    result->body_started = transfer->push_body_started;
    result->acknowledged = transfer->push_acknowledged;
    git_remote_free(remote);
    git_config_free(config);
    git_repository_free(repo);
    git_libgit2_shutdown();
    return status;
}
