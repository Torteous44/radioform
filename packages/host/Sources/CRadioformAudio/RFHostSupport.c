#include "RFHostSupport.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <membership.h>
#include <notify.h>
#include <pwd.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <dispatch/dispatch.h>

// ----------------------------------------------------------------------------
// Secure shared-memory file creation
// ----------------------------------------------------------------------------

static void set_err(char* buf, size_t size, const char* msg) {
    if (!buf || size == 0) return;
    snprintf(buf, size, "%s", msg ? msg : "unknown error");
}

static int lookup_user_guid(const char* username, guid_t* out_guid, char* err_buf, size_t err_buf_size) {
    struct passwd* pw = getpwnam(username);
    if (!pw) {
        char msg[128];
        snprintf(msg, sizeof(msg), "getpwnam(%s) failed: %s", username, strerror(errno));
        set_err(err_buf, err_buf_size, msg);
        return -1;
    }
    uuid_t uu;
    if (mbr_uid_to_uuid(pw->pw_uid, uu) != 0) {
        set_err(err_buf, err_buf_size, "mbr_uid_to_uuid failed");
        return -1;
    }
    memset(out_guid, 0, sizeof(*out_guid));
    memcpy(out_guid->g_guid, uu, sizeof(uu));
    return 0;
}

int rf_create_secure_shm_file(const char* path, char* err_buf, size_t err_buf_size) {
    if (!path || path[0] == '\0') {
        set_err(err_buf, err_buf_size, "empty path");
        errno = EINVAL;
        return -1;
    }

    struct stat st;
    if (lstat(path, &st) == 0) {
        if (!S_ISREG(st.st_mode)) {
            set_err(err_buf, err_buf_size, "refusing to replace non-regular file (symlink/dir/other)");
            errno = EEXIST;
            return -1;
        }
        if (st.st_uid != geteuid()) {
            char msg[160];
            snprintf(msg, sizeof(msg), "refusing to replace file owned by uid %u", (unsigned)st.st_uid);
            set_err(err_buf, err_buf_size, msg);
            errno = EACCES;
            return -1;
        }
        if (unlink(path) != 0) {
            char msg[160];
            snprintf(msg, sizeof(msg), "unlink of stale file failed: %s", strerror(errno));
            set_err(err_buf, err_buf_size, msg);
            return -1;
        }
    } else if (errno != ENOENT) {
        char msg[160];
        snprintf(msg, sizeof(msg), "lstat failed: %s", strerror(errno));
        set_err(err_buf, err_buf_size, msg);
        return -1;
    }

    int fd = open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR, 0600);
    if (fd < 0) {
        char msg[160];
        snprintf(msg, sizeof(msg), "open(O_CREAT|O_EXCL|O_NOFOLLOW) failed: %s", strerror(errno));
        set_err(err_buf, err_buf_size, msg);
        return -1;
    }

    if (fchmod(fd, 0600) != 0) {
        char msg[160];
        snprintf(msg, sizeof(msg), "fchmod(0600) failed: %s", strerror(errno));
        set_err(err_buf, err_buf_size, msg);
        close(fd);
        unlink(path);
        return -1;
    }

    guid_t guid;
    if (lookup_user_guid("_coreaudiod", &guid, err_buf, err_buf_size) != 0) {
        close(fd);
        unlink(path);
        return -1;
    }

    acl_t acl = acl_init(1);
    if (!acl) {
        set_err(err_buf, err_buf_size, "acl_init failed");
        close(fd);
        unlink(path);
        return -1;
    }

    int rc = -1;
    acl_entry_t entry = NULL;
    if (acl_create_entry(&acl, &entry) == 0 &&
        acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0 &&
        acl_set_qualifier(entry, &guid) == 0) {
        acl_permset_t permset = NULL;
        if (acl_get_permset(entry, &permset) == 0 &&
            acl_add_perm(permset, ACL_READ_DATA) == 0 &&
            acl_add_perm(permset, ACL_WRITE_DATA) == 0 &&
            acl_set_permset(entry, permset) == 0) {
            rc = 0;
        }
    }

    if (rc != 0) {
        set_err(err_buf, err_buf_size, "failed to build ACL entry for _coreaudiod");
        acl_free(acl);
        close(fd);
        unlink(path);
        return -1;
    }

    if (acl_set_fd(fd, acl) != 0) {
        char msg[160];
        snprintf(msg, sizeof(msg), "acl_set_fd failed: %s", strerror(errno));
        set_err(err_buf, err_buf_size, msg);
        acl_free(acl);
        close(fd);
        unlink(path);
        return -1;
    }
    acl_free(acl);

    return fd;
}

int rf_file_has_rw_acl_for_user(const char* path, const char* username) {
    if (!path || !username) return -1;
    guid_t wanted;
    char err[128];
    if (lookup_user_guid(username, &wanted, err, sizeof(err)) != 0) return -1;

    acl_t acl = acl_get_file(path, ACL_TYPE_EXTENDED);
    if (!acl) return -1;

    int result = 0;
    acl_entry_t entry = NULL;
    int entry_id = ACL_FIRST_ENTRY;
    while (acl_get_entry(acl, entry_id, &entry) == 0) {
        entry_id = ACL_NEXT_ENTRY;
        acl_tag_t tag = 0;
        if (acl_get_tag_type(entry, &tag) != 0 || tag != ACL_EXTENDED_ALLOW) continue;

        void* qual = acl_get_qualifier(entry);
        if (!qual) continue;
        int match = (memcmp(qual, &wanted, sizeof(guid_t)) == 0);
        acl_free(qual);
        if (!match) continue;

        acl_permset_t permset = NULL;
        if (acl_get_permset(entry, &permset) != 0 || !permset) continue;
        if (acl_get_perm_np(permset, ACL_READ_DATA) == 1 &&
            acl_get_perm_np(permset, ACL_WRITE_DATA) == 1) {
            result = 1;
            break;
        }
    }

    acl_free(acl);
    return result;
}

// ----------------------------------------------------------------------------
// Darwin notifications
// ----------------------------------------------------------------------------

int rf_notify_register_dispatch(const char* name,
                                int* out_token,
                                void* queue,
                                rf_notify_callback_t callback,
                                void* context) {
    if (!name || !out_token) return -1;
    dispatch_queue_t q = queue ? (dispatch_queue_t)queue : dispatch_get_main_queue();
    return notify_register_dispatch(name, out_token, q, ^(int status) {
        (void)status;
        if (callback) callback(context);
    });
}

void rf_notify_cancel(int token) {
    // Tokens start at 0; negative means "not registered".
    if (token >= 0) notify_cancel(token);
}

// ----------------------------------------------------------------------------
// Allocation counter (uses libsystem's malloc_logger hook)
// ----------------------------------------------------------------------------

typedef void (*rf_malloc_logger_t)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern rf_malloc_logger_t malloc_logger;

static _Atomic(uint64_t) g_malloc_count;
static _Atomic(uintptr_t) g_malloc_thread;
static rf_malloc_logger_t g_previous_logger;

static void rf_malloc_logger_hook(uint32_t type,
                                  uintptr_t arg1,
                                  uintptr_t arg2,
                                  uintptr_t arg3,
                                  uintptr_t arg4,
                                  uint32_t frames) {
    // Only count heap events on the thread that started the counter so other
    // test/background threads cannot make the measurement flaky.
    if ((uintptr_t)pthread_self() == atomic_load_explicit(&g_malloc_thread, memory_order_relaxed)) {
        if (type != 12) {
            atomic_fetch_add_explicit(&g_malloc_count, 1, memory_order_relaxed);
        }
    }
    rf_malloc_logger_t prev = g_previous_logger;
    if (prev) {
        prev(type, arg1, arg2, arg3, arg4, frames);
    }
}

void rf_malloc_counter_start(void) {
    atomic_store_explicit(&g_malloc_count, 0, memory_order_relaxed);
    atomic_store_explicit(&g_malloc_thread, (uintptr_t)pthread_self(), memory_order_relaxed);
    g_previous_logger = malloc_logger;
    malloc_logger = rf_malloc_logger_hook;
}

void rf_malloc_counter_stop(void) {
    if (malloc_logger == rf_malloc_logger_hook) {
        malloc_logger = g_previous_logger;
    }
    g_previous_logger = NULL;
    atomic_store_explicit(&g_malloc_thread, 0, memory_order_relaxed);
}

uint64_t rf_malloc_counter_value(void) {
    return atomic_load_explicit(&g_malloc_count, memory_order_relaxed);
}

