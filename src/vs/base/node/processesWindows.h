// Native process-tree ownership shared by the Zig launcher and ConPTY.
#pragma once
#include <windows.h>

// The caller owns a suspended process. On success the process belongs to
// the returned job and is resumed when requested. On failure the caller
// must terminate and reap the still-suspended process.
HANDLE minecode_start_in_job(HANDLE process, HANDLE thread, BOOL resume);
BOOL minecode_terminate_job(HANDLE job);
