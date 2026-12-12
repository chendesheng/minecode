// Raw directory notifications for fswatch. The workbench watcher coalesces
// create+delete pairs, which would hide the short-lived file in an atomic save.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
#include <CoreServices/CoreServices.h>
#include <dispatch/dispatch.h>
#include <unistd.h>
typedef struct {
    FILE *log;
    char *root;
    dispatch_queue_t queue;
    FSEventStreamRef stream;
} Watch;

static void events(ConstFSEventStreamRef stream, void *ctx, size_t count, void *paths,
                   const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    Watch *w = ctx;
    size_t len = strlen(w->root);
    for (size_t i = 0; i < count; ++i) {
        const char *path = ((char **)paths)[i];
        if (!(flags[i] & kFSEventStreamEventFlagItemIsFile) ||
            strncmp(path, w->root, len) || path[len] != '/') continue;
        int created = flags[i] & kFSEventStreamEventFlagItemCreated;
        int removed = flags[i] & kFSEventStreamEventFlagItemRemoved;
        if (flags[i] & kFSEventStreamEventFlagItemRenamed) {
            if (access(path, F_OK) == 0) created = 1;
            else removed = 1;
        }
        if (created) fprintf(w->log, "create file %s\n", path + len + 1);
        if (removed) fprintf(w->log, "delete file %s\n", path + len + 1);
    }
    fflush(w->log);
}
static void barrier(void *ctx) {}
static int start(Watch *w, const char *root) {
    w->root = strdup(root);
    w->queue = dispatch_queue_create("minecode.e2e.fs", NULL);
    if (!w->root || !w->queue) return 0;
    CFStringRef name = CFStringCreateWithCString(NULL, root, kCFStringEncodingUTF8);
    if (!name) return 0;
    CFArrayRef paths = CFArrayCreate(NULL, (const void **)&name, 1, &kCFTypeArrayCallBacks);
    CFRelease(name);
    if (!paths) return 0;
    FSEventStreamContext ctx = {0, w, NULL, NULL, NULL};
    w->stream = FSEventStreamCreate(NULL, events, &ctx, paths, kFSEventStreamEventIdSinceNow,
                                   0.01, kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
    CFRelease(paths);
    if (!w->stream) return 0;
    FSEventStreamSetDispatchQueue(w->stream, w->queue);
    return FSEventStreamStart(w->stream);
}
int e2e_watch_drain(Watch *w) { return 1; }
static void stop(Watch *w) {
    if (w->stream) {
        FSEventStreamStop(w->stream);
        FSEventStreamInvalidate(w->stream);
        dispatch_sync_f(w->queue, NULL, barrier);
        FSEventStreamRelease(w->stream);
    }
    if (w->queue) dispatch_release(w->queue);
    free(w->root);
}
#elif defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef struct {
    FILE *log;
    HANDLE dir;
    OVERLAPPED pending;
    DWORD buffer[16384];
} Watch;
static int watch_next(Watch *w) {
    return ReadDirectoryChangesW(w->dir, w->buffer, sizeof(w->buffer), TRUE,
        FILE_NOTIFY_CHANGE_FILE_NAME, NULL, &w->pending, NULL);
}
static int start(Watch *w, const char *root) {
    WCHAR name[32768];
    if (!MultiByteToWideChar(CP_UTF8, 0, root, -1, name, 32768)) return 0;
    w->dir = CreateFileW(name, FILE_LIST_DIRECTORY,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, NULL);
    return w->dir != INVALID_HANDLE_VALUE && watch_next(w);
}
int e2e_watch_drain(Watch *w) {
    DWORD n;
    if (!GetOverlappedResult(w->dir, &w->pending, &n, FALSE))
        return GetLastError() == ERROR_IO_INCOMPLETE;
    if (!n) return 0;
    for (DWORD pos = 0; pos < n;) {
        FILE_NOTIFY_INFORMATION *entry = (void *)((char *)w->buffer + pos);
        char name[65536];
        int len = WideCharToMultiByte(CP_UTF8, 0, entry->FileName, entry->FileNameLength / 2,
                                      name, sizeof(name)-1, NULL, NULL);
        if (!len) return 0;
        name[len] = 0;
        for (char *p = name; *p; ++p) if (*p == '\\') *p = '/';
        if (entry->Action == FILE_ACTION_ADDED || entry->Action == FILE_ACTION_RENAMED_NEW_NAME)
            fprintf(w->log, "create file %s\n", name);
        if (entry->Action == FILE_ACTION_REMOVED || entry->Action == FILE_ACTION_RENAMED_OLD_NAME)
            fprintf(w->log, "delete file %s\n", name);
        if (!entry->NextEntryOffset) break;
        pos += entry->NextEntryOffset;
    }
    fflush(w->log);
    return watch_next(w);
}
static void stop(Watch *w) {
    if (w->dir && w->dir != INVALID_HANDLE_VALUE) {
        DWORD n;
        CancelIoEx(w->dir, &w->pending);
        GetOverlappedResult(w->dir, &w->pending, &n, TRUE);
        CloseHandle(w->dir);
    }
}
#else
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <unistd.h>
typedef struct Directory { struct Directory *next; int wd; char *path; } Directory;
typedef struct { FILE *log; int fd; size_t prefix; Directory *dirs; } Watch;
static int subscribe(Watch *w, const char *path) {
    int wd = inotify_add_watch(w->fd, path, IN_CREATE|IN_DELETE|IN_MOVED_TO|IN_MOVED_FROM|IN_ONLYDIR|IN_DONT_FOLLOW);
    if (wd < 0) return errno == ENOENT;
    Directory *d = calloc(1, sizeof(*d));
    if (!d) return 0;
    d->next = w->dirs;
    w->dirs = d;
    d->wd = wd;
    d->path = strdup(path);
    if (!d->path) return 0;
    DIR *dir = opendir(path);
    if (!dir) return 0;
    struct dirent *entry;
    int ok = 1;
    while (ok && (entry = readdir(dir))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        char child[PATH_MAX];
        struct stat st;
        if (snprintf(child, sizeof(child), "%s/%s", path, entry->d_name) >= sizeof(child)) ok = 0;
        else if (!lstat(child, &st) && S_ISDIR(st.st_mode)) ok = subscribe(w, child);
    }
    closedir(dir);
    return ok;
}
static int start(Watch *w, const char *root) {
    w->fd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
    w->prefix = strlen(root) + 1;
    return w->fd >= 0 && subscribe(w, root);
}
int e2e_watch_drain(Watch *w) {
    char buf[65536] __attribute__((aligned(8)));
    ssize_t n;
    while ((n = read(w->fd, buf, sizeof(buf))) > 0) {
        for (size_t pos = 0; pos < n;) {
            struct inotify_event *evt = (void *)(buf + pos);
            pos += sizeof(*evt) + evt->len;
            if (evt->mask & IN_Q_OVERFLOW) return 0;
            Directory *d = w->dirs;
            while (d && d->wd != evt->wd) d = d->next;
            if (!d || !evt->len) continue;
            char path[PATH_MAX];
            if (snprintf(path, sizeof(path), "%s/%s", d->path, evt->name) >= sizeof(path)) return 0;
            int created = evt->mask & (IN_CREATE|IN_MOVED_TO);
            if (evt->mask & IN_ISDIR) {
                if (created && !subscribe(w, path)) return 0;
            } else fprintf(w->log, "%s file %s\n", created ? "create" : "delete", path + w->prefix);
        }
    }
    int ok = n < 0 && errno == EAGAIN;
    fflush(w->log);
    return ok;
}
static void stop(Watch *w) {
    if (w->fd >= 0) close(w->fd);
    while (w->dirs) {
        Directory *d = w->dirs;
        w->dirs = d->next;
        free(d->path);
        free(d);
    }
}
#endif

Watch *e2e_watch_start(const char *root, const char *log) {
    Watch *w = calloc(1, sizeof(*w));
    if (!w) return NULL;
#ifdef _WIN32
    WCHAR name[32768];
    if (MultiByteToWideChar(CP_UTF8, 0, log, -1, name, 32768)) w->log = _wfopen(name, L"wb");
#else
    w->log = fopen(log, "wb");
#endif
    if (!w->log) { free(w); return NULL; }
    if (!start(w, root)) { stop(w); fclose(w->log); free(w); return NULL; }
    return w;
}
void e2e_watch_stop(Watch *w) {
    stop(w);
    fclose(w->log);
    free(w);
}
