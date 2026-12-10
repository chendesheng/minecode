"""Minimal ConPTY process host for the Windows end-to-end driver.

pywinpty lowers its children to Low integrity, which breaks Windows
certificate-store access and named-object creation inside the editor. This
module creates the pseudoconsole directly so the child keeps the caller's
token, exactly like a terminal launched by the user.

The API mirrors the subset of ``subprocess.Popen`` that the driver uses:
``pid``, ``poll()``, ``wait()``, ``kill()`` and ``returncode``. Output is
delivered as bytes through a reader thread; ``read`` blocks for at most the
requested timeout and then drains everything already received.
"""
import ctypes
from ctypes import wintypes
import queue
import subprocess
import threading

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

DWORD = wintypes.DWORD
HANDLE = wintypes.HANDLE
LPVOID = ctypes.c_void_p
LPCWSTR = ctypes.c_wchar_p
LPWSTR = ctypes.c_wchar_p
BOOL = wintypes.BOOL
SIZE_T = ctypes.c_size_t
HRESULT = ctypes.c_long

INFINITE = 0xFFFFFFFF
WAIT_OBJECT_0 = 0
WAIT_TIMEOUT = 258
EXTENDED_STARTUPINFO_PRESENT = 0x00080000
CREATE_UNICODE_ENVIRONMENT = 0x00000400
STARTF_USESTDHANDLES = 0x00000100
CREATE_SUSPENDED = 0x00000004
PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = 0x00020016


class COORD(ctypes.Structure):
    _fields_ = [("X", ctypes.c_short), ("Y", ctypes.c_short)]


class STARTUPINFOW(ctypes.Structure):
    _fields_ = [
        ("cb", DWORD),
        ("lpReserved", LPWSTR),
        ("lpDesktop", LPWSTR),
        ("lpTitle", LPWSTR),
        ("dwX", DWORD),
        ("dwY", DWORD),
        ("dwXSize", DWORD),
        ("dwYSize", DWORD),
        ("dwXCountChars", DWORD),
        ("dwYCountChars", DWORD),
        ("dwFillAttribute", DWORD),
        ("dwFlags", DWORD),
        ("wShowWindow", wintypes.WORD),
        ("cbReserved2", wintypes.WORD),
        ("lpReserved2", ctypes.POINTER(ctypes.c_byte)),
        ("hStdInput", HANDLE),
        ("hStdOutput", HANDLE),
        ("hStdError", HANDLE),
    ]


class STARTUPINFOEXW(ctypes.Structure):
    _fields_ = [("StartupInfo", STARTUPINFOW), ("lpAttributeList", LPVOID)]


class PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("hProcess", HANDLE),
        ("hThread", HANDLE),
        ("dwProcessId", DWORD),
        ("dwThreadId", DWORD),
    ]


kernel32.CreatePipe.argtypes = [
    ctypes.POINTER(HANDLE), ctypes.POINTER(HANDLE), LPVOID, DWORD,
]
kernel32.CreatePipe.restype = BOOL
kernel32.InitializeProcThreadAttributeList.argtypes = [
    LPVOID, DWORD, DWORD, ctypes.POINTER(SIZE_T),
]
kernel32.InitializeProcThreadAttributeList.restype = BOOL
kernel32.UpdateProcThreadAttribute.argtypes = [
    LPVOID, DWORD, SIZE_T, LPVOID, SIZE_T, LPVOID, ctypes.POINTER(SIZE_T),
]
kernel32.UpdateProcThreadAttribute.restype = BOOL
kernel32.DeleteProcThreadAttributeList.argtypes = [LPVOID]
kernel32.CreatePseudoConsole.argtypes = [
    COORD, HANDLE, HANDLE, DWORD, ctypes.POINTER(HANDLE),
]
kernel32.CreatePseudoConsole.restype = HRESULT
kernel32.ResizePseudoConsole.argtypes = [HANDLE, COORD]
kernel32.ResizePseudoConsole.restype = HRESULT
kernel32.ClosePseudoConsole.argtypes = [HANDLE]
kernel32.ClosePseudoConsole.restype = None
kernel32.CreateProcessW.argtypes = [
    LPCWSTR, LPWSTR, LPVOID, LPVOID, BOOL, DWORD, LPVOID, LPCWSTR,
    ctypes.POINTER(STARTUPINFOW), ctypes.POINTER(PROCESS_INFORMATION),
]
kernel32.CreateProcessW.restype = BOOL
kernel32.ResumeThread.argtypes = [HANDLE]
kernel32.ResumeThread.restype = DWORD
kernel32.ReadFile.argtypes = [HANDLE, LPVOID, DWORD, ctypes.POINTER(DWORD), LPVOID]
kernel32.ReadFile.restype = BOOL
kernel32.WriteFile.argtypes = [HANDLE, LPVOID, DWORD, ctypes.POINTER(DWORD), LPVOID]
kernel32.WriteFile.restype = BOOL
kernel32.WaitForSingleObject.argtypes = [HANDLE, DWORD]
kernel32.WaitForSingleObject.restype = DWORD
kernel32.GetExitCodeProcess.argtypes = [HANDLE, ctypes.POINTER(DWORD)]
kernel32.GetExitCodeProcess.restype = BOOL
kernel32.TerminateProcess.argtypes = [HANDLE, ctypes.c_uint]
kernel32.TerminateProcess.restype = BOOL
kernel32.CloseHandle.argtypes = [HANDLE]
kernel32.CloseHandle.restype = BOOL


def _check(result, message):
    if not result:
        raise ctypes.WinError(ctypes.get_last_error(), message)


def _check_hresult(result, message):
    if result < 0:
        raise OSError(f"{message} failed: HRESULT 0x{result & 0xFFFFFFFF:08x}")


class ConPtyProcess:
    """A process attached to a Windows pseudoconsole, with the caller's token."""

    def __init__(self, argv, cwd, env, cols, rows):
        self.returncode = None
        self.killed = False
        self._queue = queue.Queue()
        self.read_error = None
        self._eof = threading.Event()
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._console = HANDLE()
        self._input = HANDLE()
        self._output = HANDLE()
        self._process = None
        self._thread = None
        self.pid = None
        pseudo_input = HANDLE()
        pseudo_output = HANDLE()
        attributes = None
        try:
            _check(kernel32.CreatePipe(ctypes.byref(pseudo_input), ctypes.byref(self._input),
                                       None, 0), "CreatePipe")
            _check(kernel32.CreatePipe(ctypes.byref(self._output), ctypes.byref(pseudo_output),
                                       None, 0), "CreatePipe")
            size = COORD(int(cols), int(rows))
            _check_hresult(kernel32.CreatePseudoConsole(
                size, pseudo_input, pseudo_output, 0, ctypes.byref(self._console)),
                "CreatePseudoConsole")

            size_needed = SIZE_T(0)
            kernel32.InitializeProcThreadAttributeList(None, 1, 0, ctypes.byref(size_needed))
            attributes = ctypes.create_string_buffer(size_needed.value)
            _check(kernel32.InitializeProcThreadAttributeList(
                ctypes.cast(attributes, LPVOID), 1, 0, ctypes.byref(size_needed)),
                "InitializeProcThreadAttributeList")
            _check(kernel32.UpdateProcThreadAttribute(
                ctypes.cast(attributes, LPVOID), 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                self._console, ctypes.sizeof(HANDLE), None, None),
                "UpdateProcThreadAttribute")

            startup = STARTUPINFOEXW()
            startup.StartupInfo.cb = ctypes.sizeof(STARTUPINFOEXW)
            # Match node-pty: let ConPTY supply the client's standard handles
            # even when this test runner's own stdio is redirected.
            startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES
            startup.StartupInfo.hStdInput = None
            startup.StartupInfo.hStdOutput = None
            startup.StartupInfo.hStdError = None
            startup.lpAttributeList = ctypes.cast(attributes, LPVOID)

            command_line = ctypes.create_unicode_buffer(
                subprocess.list2cmdline([str(arg) for arg in argv]))
            entries = [f"{key}={value}" for key, value in env.items()
                       if value is not None and "=" not in key]
            entries.sort(key=str.upper)
            environment = ctypes.create_unicode_buffer("\0".join(entries) + "\0\0")
            info = PROCESS_INFORMATION()
            _check(kernel32.CreateProcessW(
                str(argv[0]), command_line, None, None, False,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED,
                ctypes.cast(environment, LPVOID), str(cwd),
                ctypes.byref(startup.StartupInfo), ctypes.byref(info)),
                "CreateProcessW")
            self._process = info.hProcess
            self.pid = info.dwProcessId
            self._thread = info.hThread
            # The pseudoconsole holds its own references after CreateProcess.
            kernel32.CloseHandle(pseudo_input)
            pseudo_input = None
            kernel32.CloseHandle(pseudo_output)
            pseudo_output = None
            self._reader = threading.Thread(target=self._read_output, daemon=True)
            self._reader.start()
            # Mirror the native pty host: start the reader first, then let the
            # suspended client run so its console handles are ready.
            if kernel32.ResumeThread(self._thread) == 0xFFFFFFFF:
                raise ctypes.WinError(ctypes.get_last_error(), "ResumeThread")
            kernel32.CloseHandle(self._thread)
            self._thread = None
        except BaseException:
            self.close()
            raise
        finally:
            if attributes is not None:
                kernel32.DeleteProcThreadAttributeList(ctypes.cast(attributes, LPVOID))
            for handle in (pseudo_input, pseudo_output):
                if handle:
                    kernel32.CloseHandle(handle)

    def _read_output(self):
        buffer = ctypes.create_string_buffer(65536)
        read = DWORD(0)
        while not self._stop.is_set():
            ok = kernel32.ReadFile(self._output, buffer, len(buffer),
                                   ctypes.byref(read), None)
            if not ok:
                self.read_error = ctypes.get_last_error()
                break
            if read.value == 0:
                break
            self._queue.put(bytes(buffer.raw[:read.value]))
        self._eof.set()

    def read(self, timeout):
        try:
            first = self._queue.get(timeout=timeout)
        except queue.Empty:
            return b""
        chunks = [first]
        while True:
            try:
                chunks.append(self._queue.get_nowait())
            except queue.Empty:
                break
        return b"".join(chunks)

    def write(self, data):
        data = bytes(data)
        offset = 0
        while offset < len(data):
            chunk = data[offset:offset + 65536]
            buffer = ctypes.create_string_buffer(chunk, len(chunk))
            written = DWORD(0)
            _check(kernel32.WriteFile(self._input, buffer, len(chunk),
                                      ctypes.byref(written), None), "WriteFile")
            if written.value == 0:
                raise BrokenPipeError("ConPTY input pipe closed")
            offset += written.value

    def resize(self, cols, rows):
        if self._console:
            _check_hresult(kernel32.ResizePseudoConsole(
                self._console, COORD(int(cols), int(rows))), "ResizePseudoConsole")

    def poll(self):
        if self.returncode is not None:
            return self.returncode
        result = kernel32.WaitForSingleObject(self._process, 0)
        if result == WAIT_TIMEOUT:
            return None
        if result != WAIT_OBJECT_0:
            raise ctypes.WinError(ctypes.get_last_error(), "WaitForSingleObject")
        code = DWORD(0)
        _check(kernel32.GetExitCodeProcess(self._process, ctypes.byref(code)),
               "GetExitCodeProcess")
        self.returncode = code.value
        return self.returncode

    def wait(self, timeout=None):
        if self.poll() is not None:
            return self.returncode
        milliseconds = INFINITE if timeout is None else max(0, int(timeout * 1000))
        result = kernel32.WaitForSingleObject(self._process, milliseconds)
        if result == WAIT_TIMEOUT:
            raise subprocess.TimeoutExpired("minecode", timeout)
        if result != WAIT_OBJECT_0:
            raise ctypes.WinError(ctypes.get_last_error(), "WaitForSingleObject")
        self.poll()
        return self.returncode

    def kill(self):
        self.killed = True
        if self._process and self.poll() is None:
            _check(kernel32.TerminateProcess(self._process, 1), "TerminateProcess")

    def close(self):
        self._stop.set()
        if self._process:
            try:
                if self.poll() is None:
                    self.kill()
            except Exception:
                pass
        with self._lock:
            console = self._console
            self._console = None
        if console:
            kernel32.ClosePseudoConsole(console)
        reader = getattr(self, "_reader", None)
        if reader is not None:
            reader.join(timeout=5)
        for name in ("_thread", "_input", "_output", "_process"):
            handle = getattr(self, name, None)
            if handle:
                kernel32.CloseHandle(handle)
                setattr(self, name, None)

    def __del__(self):
        try:
            self.close()
        except Exception:
            pass
