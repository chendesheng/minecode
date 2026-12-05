// Windows adaptation of the process-tree boundary in vs/base/node/processes.ts.
#include "processesWindows.h"

HANDLE minecode_start_in_job(HANDLE process, HANDLE thread, BOOL resume) {
    HANDLE job = CreateJobObjectW(NULL, NULL);
    if (!job) return NULL;
    if (!AssignProcessToJobObject(job, process) || (resume && ResumeThread(thread) == (DWORD)-1)) {
        CloseHandle(job);
        return NULL;
    }
    return job;
}

BOOL minecode_terminate_job(HANDLE job) {
    return TerminateJobObject(job, 1);
}
