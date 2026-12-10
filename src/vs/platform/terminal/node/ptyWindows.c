// Native ConPTY boundary corresponding to node-pty's Windows process host.
// ConPTY requires synchronous pipes; independent reader/writer/exit threads
// publish readiness to the owning window dispatcher. No editor state is
// accessed from these threads.
#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include "../../../base/node/processesWindows.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define BUFFER_CAPACITY (1024u * 1024u)

typedef void (*ReadyCallback)(void *);
typedef struct EnvOverride {
    const wchar_t *key;
    const wchar_t *value;
} EnvOverride;

typedef struct Pty {
    HPCON console;
    HANDLE job, process, input, output, reader, writer, waiter, exit_event;
    CRITICAL_SECTION lock;
    CONDITION_VARIABLE changed;
    unsigned char *incoming, *outgoing;
    size_t incoming_len, outgoing_len;
    BOOL closing, input_done, exit_ready, write_failed;
    DWORD exit_code;
    ReadyCallback ready;
    void *context;
} Pty;

static void signal_locked(Pty *pty) {
    if (!pty->closing && pty->ready) pty->ready(pty->context);
}

static DWORD WINAPI read_output(void *context) {
    Pty *pty = context;
    unsigned char buffer[32768];
    DWORD count;
    while (ReadFile(pty->output, buffer, sizeof(buffer), &count, NULL) && count) {
        EnterCriticalSection(&pty->lock);
        while (!pty->closing && pty->incoming_len + count > BUFFER_CAPACITY)
            SleepConditionVariableCS(&pty->changed, &pty->lock, INFINITE);
        // Continue draining during shutdown; ClosePseudoConsole can wait
        // for the output pipe, so dropping unread bytes is necessary then.
        if (!pty->closing) {
            memcpy(pty->incoming + pty->incoming_len, buffer, count);
            pty->incoming_len += count;
            signal_locked(pty);
        }
        LeaveCriticalSection(&pty->lock);
    }
    return 0;
}

static DWORD WINAPI write_input(void *context) {
    Pty *pty = context;
    unsigned char buffer[32768];
    for (;;) {
        EnterCriticalSection(&pty->lock);
        while (!pty->closing && !pty->input_done && !pty->outgoing_len)
            SleepConditionVariableCS(&pty->changed, &pty->lock, INFINITE);
        if (pty->closing || pty->input_done) {
            LeaveCriticalSection(&pty->lock);
            return 0;
        }
        DWORD count = (DWORD)(pty->outgoing_len > sizeof(buffer) ? sizeof(buffer) : pty->outgoing_len);
        memcpy(buffer, pty->outgoing, count);
        pty->outgoing_len -= count;
        memmove(pty->outgoing, pty->outgoing + count, pty->outgoing_len);
        LeaveCriticalSection(&pty->lock);
        DWORD offset = 0;
        while (offset < count) {
            DWORD written = 0;
            if (!WriteFile(pty->input, buffer + offset, count - offset, &written, NULL) || !written) {
                EnterCriticalSection(&pty->lock);
                pty->write_failed = TRUE;
                LeaveCriticalSection(&pty->lock);
                return 0;
            }
            offset += written;
        }
    }
}

static DWORD WINAPI wait_exit(void *context) {
    Pty *pty = context;
    WaitForSingleObject(pty->process, INFINITE);
    DWORD code = 0;
    GetExitCodeProcess(pty->process, &code);
    EnterCriticalSection(&pty->lock);
    pty->input_done = TRUE;
    WakeAllConditionVariable(&pty->changed);
    HPCON console = pty->console;
    pty->console = NULL;
    LeaveCriticalSection(&pty->lock);

    // Cancel a writer stuck in WriteFile and keep the reader running while
    // closing ConPTY. Only publish exit after all output has been drained.
    CancelSynchronousIo(pty->writer);
    if (console) ClosePseudoConsole(console);
    WaitForSingleObject(pty->writer, INFINITE);
    CloseHandle(pty->input);
    pty->input = NULL;
    WaitForSingleObject(pty->reader, INFINITE);
    EnterCriticalSection(&pty->lock);
    pty->exit_code = code;
    pty->exit_ready = TRUE;
    SetEvent(pty->exit_event);
    signal_locked(pty);
    LeaveCriticalSection(&pty->lock);
    return 0;
}

static const wchar_t *name_end(const wchar_t *entry) {
    // Windows drive-current-directory entries begin with '='.
    return wcschr(entry + (entry[0] == L'='), L'=');
}

static BOOL overridden(const EnvOverride *env, size_t count, const wchar_t *key, size_t len) {
    for (size_t i = 0; i < count; ++i)
        if (wcslen(env[i].key) == len && !_wcsnicmp(env[i].key, key, len)) return TRUE;
    return FALSE;
}

static int env_compare(const void *left, const void *right) {
    return _wcsicmp(*(const wchar_t *const *)left, *(const wchar_t *const *)right);
}

// Merge the actual UTF-16 process environment with explicit overrides.
// Windows environment names are case-insensitive; entries are sorted and
// the block always ends with two NULs for CreateProcessW.
static wchar_t *environment_block(const EnvOverride *env, size_t count, BOOL inherit) {
    wchar_t *inherited = inherit ? GetEnvironmentStringsW() : NULL;
    if (inherit && !inherited) return NULL;
    size_t capacity = count;
    if (inherited) for (wchar_t *p = inherited; *p; p += wcslen(p) + 1) ++capacity;
    const wchar_t **entries = calloc(capacity ? capacity : 1, sizeof(*entries));
    wchar_t **owned = calloc(count ? count : 1, sizeof(*owned));
    wchar_t *block = NULL;
    size_t used = 0, chars = 1;
    if (!entries || !owned) goto cleanup;

    if (inherited) for (wchar_t *p = inherited; *p; p += wcslen(p) + 1) {
        const wchar_t *end = name_end(p);
        if (end && !overridden(env, count, p, (size_t)(end - p))) entries[used++] = p;
    }
    for (size_t i = 0; i < count; ++i) {
        const EnvOverride *entry = &env[i];
        size_t key_len = wcslen(entry->key);
        if (overridden(env + i + 1, count - i - 1, entry->key, key_len) || !entry->value) continue;
        size_t value_len = wcslen(entry->value);
        owned[i] = malloc((key_len + value_len + 2) * sizeof(wchar_t));
        if (!owned[i]) goto cleanup;
        memcpy(owned[i], entry->key, key_len * sizeof(wchar_t));
        owned[i][key_len] = L'=';
        memcpy(owned[i] + key_len + 1, entry->value, (value_len + 1) * sizeof(wchar_t));
        entries[used++] = owned[i];
    }
    qsort(entries, used, sizeof(*entries), env_compare);
    for (size_t i = 0; i < used; ++i) chars += wcslen(entries[i]) + 1;
    if (chars < 2) chars = 2;
    block = calloc(chars, sizeof(wchar_t));
    if (!block) goto cleanup;
    wchar_t *dest = block;
    for (size_t i = 0; i < used; ++i) {
        size_t len = wcslen(entries[i]) + 1;
        memcpy(dest, entries[i], len * sizeof(wchar_t));
        dest += len;
    }
cleanup:
    if (inherited) FreeEnvironmentStringsW(inherited);
    if (owned) for (size_t i = 0; i < count; ++i) free(owned[i]);
    free(owned);
    free(entries);
    return block;
}

static COORD dimensions(uint16_t cols, uint16_t rows) {
    COORD size = { (SHORT)(cols > 32767 ? 32767 : cols), (SHORT)(rows > 32767 ? 32767 : rows) };
    return size;
}

static void destroy(Pty *pty) {
    if (!pty) return;
    EnterCriticalSection(&pty->lock);
    pty->closing = TRUE;
    pty->ready = NULL;
    WakeAllConditionVariable(&pty->changed);
    LeaveCriticalSection(&pty->lock);

    if (pty->job) {
        minecode_terminate_job(pty->job);
        CloseHandle(pty->job);
    } else if (pty->process) {
        // Job setup failed before the suspended shell could run.
        TerminateProcess(pty->process, 1);
    }
    if (pty->waiter) {
        WaitForSingleObject(pty->waiter, INFINITE);
    } else {
        // Partial startup failure: no waiter owns the console or pipes.
        if (pty->writer) {
            CancelSynchronousIo(pty->writer);
            WaitForSingleObject(pty->writer, INFINITE);
        }
        if (pty->input) { CloseHandle(pty->input); pty->input = NULL; }
        if (!pty->reader && pty->output) { CloseHandle(pty->output); pty->output = NULL; }
        if (pty->console) { ClosePseudoConsole(pty->console); pty->console = NULL; }
        if (pty->reader) WaitForSingleObject(pty->reader, INFINITE);
    }
    if (pty->output) CloseHandle(pty->output);
    if (pty->input) CloseHandle(pty->input);
    if (pty->reader) CloseHandle(pty->reader);
    if (pty->writer) CloseHandle(pty->writer);
    if (pty->waiter) CloseHandle(pty->waiter);
    if (pty->process) CloseHandle(pty->process);
    if (pty->exit_event) CloseHandle(pty->exit_event);
    DeleteCriticalSection(&pty->lock);
    free(pty->incoming);
    free(pty->outgoing);
    free(pty);
}

void *minecode_conpty_spawn(const wchar_t *executable, wchar_t *command_line,
                           const wchar_t *cwd, const EnvOverride *environment,
                           size_t env_count, BOOL inherit, uint16_t cols, uint16_t rows,
                           uint32_t *pid) {
    Pty *pty = calloc(1, sizeof(*pty));
    if (!pty) return NULL;
    InitializeCriticalSection(&pty->lock);
    InitializeConditionVariable(&pty->changed);
    pty->incoming = malloc(BUFFER_CAPACITY);
    pty->outgoing = malloc(BUFFER_CAPACITY);
    HANDLE pseudo_input = NULL, pseudo_output = NULL;
    LPPROC_THREAD_ATTRIBUTE_LIST attributes = NULL;
    BOOL attrs_ready = FALSE;
    wchar_t *env = NULL;
    if (!pty->incoming || !pty->outgoing) goto failure;
    if (!CreatePipe(&pseudo_input, &pty->input, NULL, 0)) goto failure;
    if (!CreatePipe(&pty->output, &pseudo_output, NULL, 0)) goto failure;
    if (FAILED(CreatePseudoConsole(dimensions(cols, rows), pseudo_input, pseudo_output, 0, &pty->console))) goto failure;

    SIZE_T attr_size = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &attr_size);
    attributes = malloc(attr_size);
    if (!attributes || !InitializeProcThreadAttributeList(attributes, 1, 0, &attr_size)) goto failure;
    attrs_ready = TRUE;
    if (!UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                   pty->console, sizeof(HPCON), NULL, NULL)) goto failure;
    env = environment_block(environment, env_count, inherit);
    if (!env) goto failure;
    STARTUPINFOEXW startup = {0};
    startup.StartupInfo.cb = sizeof(startup);
    // Match node-pty: let ConPTY supply the client's standard handles even
    // when the parent is running with redirected stdin/stdout (e.g. CI).
    // Otherwise the shell can read EOF from the test runner and exit before
    // the terminal input queue has a chance to deliver a command.
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.lpAttributeList = attributes;
    PROCESS_INFORMATION info = {0};
    if (!CreateProcessW(executable, command_line, NULL, NULL, FALSE,
                        EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED,
                        env, cwd, &startup.StartupInfo, &info)) goto failure;
    // The documented ConPTY lifecycle releases these ends after attaching
    // the child, not before the child has been created.
    CloseHandle(pseudo_input); pseudo_input = NULL;
    CloseHandle(pseudo_output); pseudo_output = NULL;
    pty->process = info.hProcess;
    *pid = info.dwProcessId;
    pty->job = minecode_start_in_job(info.hProcess, info.hThread, TRUE);
    CloseHandle(info.hThread);
    if (!pty->job) goto failure;

    pty->exit_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!pty->exit_event) goto failure;
    pty->reader = CreateThread(NULL, 0, read_output, pty, 0, NULL);
    if (!pty->reader) goto failure;
    pty->writer = CreateThread(NULL, 0, write_input, pty, 0, NULL);
    if (!pty->writer) goto failure;
    pty->waiter = CreateThread(NULL, 0, wait_exit, pty, 0, NULL);
    if (!pty->waiter) goto failure;
    DeleteProcThreadAttributeList(attributes);
    free(attributes);
    free(env);
    return pty;

failure:
    if (pseudo_input) CloseHandle(pseudo_input);
    if (pseudo_output) CloseHandle(pseudo_output);
    if (attrs_ready) DeleteProcThreadAttributeList(attributes);
    free(attributes);
    free(env);
    destroy(pty);
    return NULL;
}

void minecode_conpty_terminate(void *context) {
    Pty *pty = context;
    if (!pty) return;
    EnterCriticalSection(&pty->lock);
    pty->closing = TRUE;
    pty->ready = NULL;
    WakeAllConditionVariable(&pty->changed);
    LeaveCriticalSection(&pty->lock);
    if (pty->job) {
        minecode_terminate_job(pty->job);
    } else if (pty->process) {
        TerminateProcess(pty->process, 1);
    }
}

void minecode_conpty_destroy(void *context) { destroy(context); }

void minecode_conpty_ready(void *context, ReadyCallback ready, void *callback_context) {
    Pty *pty = context;
    EnterCriticalSection(&pty->lock);
    pty->ready = ready;
    pty->context = callback_context;
    if (pty->incoming_len || pty->exit_ready) signal_locked(pty);
    LeaveCriticalSection(&pty->lock);
}

size_t minecode_conpty_read(void *context, unsigned char *buffer, size_t capacity) {
    Pty *pty = context;
    EnterCriticalSection(&pty->lock);
    size_t count = pty->incoming_len < capacity ? pty->incoming_len : capacity;
    memcpy(buffer, pty->incoming, count);
    pty->incoming_len -= count;
    memmove(pty->incoming, pty->incoming + count, pty->incoming_len);
    WakeAllConditionVariable(&pty->changed);
    LeaveCriticalSection(&pty->lock);
    return count;
}

BOOL minecode_conpty_write(void *context, const unsigned char *bytes, size_t len) {
    Pty *pty = context;
    EnterCriticalSection(&pty->lock);
    BOOL ok = !pty->closing && !pty->input_done && !pty->write_failed && len <= BUFFER_CAPACITY - pty->outgoing_len;
    if (ok) {
        memcpy(pty->outgoing + pty->outgoing_len, bytes, len);
        pty->outgoing_len += len;
        WakeAllConditionVariable(&pty->changed);
    }
    LeaveCriticalSection(&pty->lock);
    return ok;
}

BOOL minecode_conpty_resize(void *context, uint16_t cols, uint16_t rows) {
    Pty *pty = context;
    EnterCriticalSection(&pty->lock);
    BOOL ok = !pty->console || SUCCEEDED(ResizePseudoConsole(pty->console, dimensions(cols, rows)));
    LeaveCriticalSection(&pty->lock);
    return ok;
}

BOOL minecode_conpty_wait(void *context, uint32_t timeout) {
    Pty *pty = context;
    return WaitForSingleObject(pty->exit_event, timeout) == WAIT_OBJECT_0;
}

uint32_t minecode_conpty_exit_code(void *context) {
    Pty *pty = context;
    WaitForSingleObject(pty->exit_event, INFINITE);
    return pty->exit_code;
}
