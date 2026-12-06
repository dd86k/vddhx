/// Privileged opens: an elevated copy of vddhx opens the target and hands the
/// handle back, so the editor never runs privileged.
///
/// Posix: pkexec. The fd comes back over a socketpair on stdin/stdout (the only
/// fds pkexec keeps). Windows: UAC. The helper duplicates the handle into this
/// process and exits with its value.
module elevate;

import core.atomic : atomicLoad, atomicStore, cas;
import core.thread : Thread;
import std.file : thisExePath;

import ddhx.document : INVALID_OSHANDLE, OSHANDLE;
import os.error : OSException;

/// Argument for the elevated copy, main passes the rest to elevate_helper
/// before SDL init.
enum string ELEVATE_ARG = "--elevated-open";

/// Elevated open request and its answer.
struct Elevated
{
    /// File or device to open.
    string path;
    /// Open read-write, read-only otherwise.
    bool write;
    /// Replaces the handle of the open document at `path` (Reload).
    bool reload;
    /// INVALID_OSHANDLE on failure. Owned by the poller.
    OSHANDLE handle = INVALID_OSHANDLE;
    /// Failure reason for the status bar.
    string error;
}

/// Whether `e` is a permission error, the only one elevation fixes.
bool elevate_denied(Exception e)
{
    OSException os = cast(OSException) e;
    if (os is null)
        return false;
    version (Windows)
    {
        import core.sys.windows.winerror : ERROR_ACCESS_DENIED, ERROR_PRIVILEGE_NOT_HELD;
        return os.oscode == ERROR_ACCESS_DENIED || os.oscode == ERROR_PRIVILEGE_NOT_HELD;
    }
    else
    {
        import core.stdc.errno : EACCES, EPERM;
        return os.oscode == EACCES || os.oscode == EPERM;
    }
}

/// Request `path` opened by an elevated copy. Runs on its own thread since the
/// OS prompt can wait indefinitely. `wake` is called once elevate_poll has an
/// answer. `reload` is passed back in the answer.
/// Returns: false if a request is already pending.
bool elevate_request(string path, bool write, bool reload, void function() nothrow wake)
{
    if (cas(&running, false, true) == false)
        return false;
    pending = Elevated(path, write, reload);
    Thread t = new Thread({
        try
            elevate_run(pending);
        catch (Exception e)
            pending.error = e.msg;
        atomicStore(finished, true);
        wake();
    });
    t.isDaemon = true;
    t.start();
    return true;
}

/// Take the answer to the last request, if any.
bool elevate_poll(out Elevated answer)
{
    if (atomicLoad(finished) == false)
        return false;
    answer = pending;
    atomicStore(finished, false);
    atomicStore(running, false);
    return true;
}

private __gshared Elevated pending;
private shared bool running, finished;

/// Windows helper exit code bit marking a Win32 error in the low 16 bits.
private enum uint FAILED = 0x8000_0000;

/// What a Windows helper exit code holds.
private enum HelperExit
{
    handle, /// Handle duplicated into this process.
    error,  /// Win32 error.
    crash,  /// Neither, the helper died: crash status or D runtime exit.
}

/// Read Windows helper exit `code`, `value` gets the handle, Win32 error or
/// the code itself.
private HelperExit helper_exit(uint code, out uint value)
{
    if ((code & 0xFFFF_0000) == FAILED)
    {
        value = code & 0xFFFF;
        return HelperExit.error;
    }
    value = code;
    // Kernel handles are nonzero multiples of 4 below FAILED.
    if (code == 0 || (code & 3) != 0 || (code & FAILED) != 0)
        return HelperExit.crash;
    return HelperExit.handle;
}

unittest
{
    uint v;
    assert(helper_exit(0x8000_0005, v) == HelperExit.error && v == 5);     // access denied
    assert(helper_exit(0x1A4, v) == HelperExit.handle && v == 0x1A4);
    assert(helper_exit(0xC000_0005, v) == HelperExit.crash);               // access violation
    assert(helper_exit(1, v) == HelperExit.crash);                         // uncaught D exception
    assert(helper_exit(0, v) == HelperExit.crash);
}

version (Posix)
{
    import core.sys.posix.sys.socket;
    import core.sys.posix.sys.uio : iovec;
    import core.sys.posix.unistd : close;

    /// Elevated side: open `args[0]` (`args[1]`: "r" or "rw"), send the fd or errno
    /// down stdout.
    int elevate_helper(string[] args)
    {
        import core.stdc.errno : EINVAL, errno;
        import core.sys.posix.fcntl : open, O_RDONLY, O_RDWR, O_NOCTTY;
        import std.string : toStringz;

        if (args.length < 2)
            return send(EINVAL, -1);
        int flags = (args[1] == "rw" ? O_RDWR : O_RDONLY) | O_NOCTTY;
        int fd = open(args[0].toStringz, flags);
        return send(fd < 0 ? errno : 0, fd);
    }

    /// Send `status` and `fd` (if valid) down stdout, 0 on success.
    private int send(int status, int fd)
    {
        iovec iov = iovec(&status, status.sizeof);
        msghdr msg;
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;

        ubyte[CMSG_SPACE(int.sizeof)] control;
        if (fd >= 0)
        {
            msg.msg_control = control.ptr;
            msg.msg_controllen = control.length;
            cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
            cmsg.cmsg_level = SOL_SOCKET;
            cmsg.cmsg_type  = SCM_RIGHTS;
            cmsg.cmsg_len   = CMSG_LEN(int.sizeof);
            *cast(int*) CMSG_DATA(cmsg) = fd;
        }
        return sendmsg(1, &msg, 0) < 0 ? 1 : 0;
    }

    /// Run the helper under pkexec and fill `job` with its fd or error.
    private void elevate_run(ref Elevated job)
    {
        import core.stdc.string : strerror;
        import std.process : Pid, spawnProcess, wait, Config;
        import std.stdio : File, stderr;
        import std.string : fromStringz;

        int[2] sv;
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) < 0)
            throw new OSException("socketpair");
        scope(exit) close(sv[0]);

        Pid pid;
        {
            File chan;
            chan.fdopen(sv[1], "r+b"); // owns sv[1] now, the child's end
            pid = spawnProcess(["pkexec", thisExePath(), ELEVATE_ARG, job.path, job.write ? "rw" : "r"],
                chan, chan, stderr, null, Config.none);
        }

        int status = -1;
        iovec iov = iovec(&status, status.sizeof);
        ubyte[CMSG_SPACE(int.sizeof)] control;
        msghdr msg;
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.ptr;
        msg.msg_controllen = control.length;
        // Empty if pkexec gave up before running the helper.
        ptrdiff_t got = recvmsg(sv[0], &msg, 0);
        int code = wait(pid);

        if (got == status.sizeof && status == 0)
        {
            cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
            if (cmsg && cmsg.cmsg_type == SCM_RIGHTS)
                job.handle = *cast(int*) CMSG_DATA(cmsg);
            else
                job.error = "no descriptor came back";
        }
        else if (got == status.sizeof)
            job.error = strerror(status).fromStringz.idup;
        else if (code == 126)
            job.error = "authorization dismissed";
        else if (code == 127)
            job.error = "not authorized, or no authentication agent";
        else
            job.error = "pkexec failed";
    }
}

version (Windows)
{
    import core.sys.windows.windows;

    /// Exit code for Win32 error `err`, see helper_exit.
    private int failed(DWORD err)
    {
        return FAILED | (err & 0xFFFF);
    }

    /// Elevated side: open `args[0]` (`args[1]`: "r" or "rw"), duplicate the handle
    /// into process `args[2]`, exit with its value.
    int elevate_helper(string[] args)
    {
        import std.conv : to;
        import std.utf : toUTF16z;

        if (args.length < 3)
            return failed(ERROR_INVALID_PARAMETER);
        DWORD access = GENERIC_READ | (args[1] == "rw" ? GENERIC_WRITE : 0);
        DWORD pid;
        try
            pid = args[2].to!DWORD;
        catch (Exception)
            return failed(ERROR_INVALID_PARAMETER);

        HANDLE parent = OpenProcess(PROCESS_DUP_HANDLE, FALSE, pid);
        if (parent is null)
            return failed(GetLastError());
        scope(exit) CloseHandle(parent);

        HANDLE h = CreateFileW(args[0].toUTF16z, access, FILE_SHARE_READ | FILE_SHARE_WRITE,
            null, OPEN_EXISTING, 0, null);
        if (h == INVALID_HANDLE_VALUE)
            return failed(GetLastError());

        HANDLE dup;
        if (DuplicateHandle(GetCurrentProcess(), h, parent, &dup, 0, FALSE,
                DUPLICATE_SAME_ACCESS | DUPLICATE_CLOSE_SOURCE) == FALSE)
            return failed(GetLastError());
        // Handles only use 32 significant bits, even on 64-bit.
        return cast(int) dup;
    }

    /// Run the helper through UAC and fill `job` with its handle or error.
    private void elevate_run(ref Elevated job)
    {
        import std.format : format;
        import std.process : escapeWindowsArgument, thisProcessID;
        import std.utf : toUTF16z;

        string params = format("%s %s %s %d", ELEVATE_ARG, escapeWindowsArgument(job.path),
            job.write ? "rw" : "r", thisProcessID);

        SHELLEXECUTEINFOW sei;
        sei.cbSize = sei.sizeof;
        sei.fMask = SEE_MASK_NOCLOSEPROCESS;
        sei.lpVerb = "runas"w.ptr;
        sei.lpFile = thisExePath().toUTF16z;
        sei.lpParameters = params.toUTF16z;
        sei.nShow = SW_HIDE;
        if (ShellExecuteExW(&sei) == FALSE)
        {
            if (GetLastError() == ERROR_CANCELLED)
                job.error = "elevation declined";
            else
                throw new OSException("ShellExecuteExW");
            return;
        }
        scope(exit) CloseHandle(sei.hProcess);

        WaitForSingleObject(sei.hProcess, INFINITE);
        DWORD code;
        if (GetExitCodeProcess(sei.hProcess, &code) == FALSE)
            throw new OSException("GetExitCodeProcess");
        uint value;
        final switch (helper_exit(code, value))
        {
        case HelperExit.handle:
            job.handle = cast(HANDLE) cast(size_t) value;
            break;
        case HelperExit.error:
            job.error = new OSException(null, value).msg;
            break;
        case HelperExit.crash:
            job.error = format("the elevated copy failed (exit code 0x%08X)", value);
            break;
        }
    }
}
