/// Watch files for changes from a background thread, so what they hold can be
/// loaded again.
///
/// Each file's folder is watched, so saves that rename a new copy over the
/// file are seen. Changes settle before they count, since a save can be many
/// writes. File times are compared on a timer for what native events miss:
/// network shares, folders made later, systems without native support.
/// Only depends on druntime and Phobos.
/// Authors: dd86k <dd@dax.moe>
module watch;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.file : DirEntry;
import std.path : absolutePath, baseName, buildNormalizedPath, dirName, filenameCmp;

version (linux)
    version = WatchInotify;
else version (Windows)
    version = WatchWindows;
// TODO: kqueue for macOS and the BSDs, which poll for now.

/// FileWatcher timing.
struct WatchOptions
{
    Duration settle = 100.msecs;  /// quiet time after the last change before it counts
    Duration interval = 2.seconds; /// time between file time checks
    bool native = true;            /// use native events, false to only check file times
}

/// Subscription from FileWatcher.add, handle to remove it.
final class FileWatch
{
    /// Full path of the watched file.
    string path() const
    {
        return file;
    }

    private string file;
    private void delegate(string) fn;
    private bool removed;
}

/// Files watched for changes. Calls run on the thread calling dispatch.
final class FileWatcher
{
    /// Watcher calling `wake` from its thread when changes are ready to
    /// dispatch. `wake` must be thread-safe, or null to only dispatch on a
    /// timer of the caller's own.
    this(void delegate() nothrow wake = null, WatchOptions options = WatchOptions.init)
    {
        this.wake = wake;
        this.options = options;
        lock = new Mutex;
    }

    /// Call `fn` with the full path of `path` once it changed, appeared or
    /// went away, through dispatch.
    FileWatch add(string path, void delegate(string path) fn)
    {
        FileWatch w = new FileWatch;
        w.file = buildNormalizedPath(absolutePath(path));
        w.fn = fn;
        watches ~= w;

        lock.lock();
        scope (exit)
            lock.unlock();
        if (Entry* e = w.file in files)
        {
            ++e.subs;
            return w;
        }
        string dir = dirName(w.file);
        files[w.file] = Entry(dir, baseName(w.file), stampOf(w.file), MonoTime.init, Stamp.init, 1);
        if (Folder* f = dir in folders)
            ++f.files;
        else
            folders[dir] = Folder(1);
        if (thread is null)
        {
            platformOpen();
            thread = new Thread(&run);
            thread.isDaemon = true; // NOTE: Else a missing close keeps the process alive.
            thread.start();
        }
        else
            nudge();
        return w;
    }

    /// Stop the calls of `w`. Safe to call twice or from a call.
    void remove(FileWatch w)
    {
        if (w is null || w.removed)
            return;
        w.removed = true;
        foreach (size_t i, FileWatch o; watches)
            if (o is w)
            {
                watches = watches[0 .. i] ~ watches[i + 1 .. $];
                break;
            }

        lock.lock();
        scope (exit)
            lock.unlock();
        Entry* e = w.file in files;
        if (e is null || --e.subs)
            return;
        Folder* f = e.dir in folders;
        files.remove(w.file);
        if (f && --f.files == 0)
            nudge(); // the thread closes it
    }

    /// Run the calls for files that changed and settled. True if any ran.
    bool dispatch()
    {
        string[] got;
        lock.lock();
        got = ready;
        ready = null;
        lock.unlock();

        bool ran;
        foreach (string path; got)
            foreach (FileWatch w; watches.dup) // calls may add or remove
            {
                if (w.removed || w.file != path)
                    continue;
                w.fn(path);
                ran = true;
            }
        return ran;
    }

    /// Stop the thread and drop every watch.
    void close()
    {
        if (thread)
        {
            lock.lock();
            stopping = true;
            nudge();
            lock.unlock();
            thread.join(false);
            thread = null;
            platformClose();
        }
        foreach (FileWatch w; watches)
            w.removed = true;
        watches = null;
        files = null;
        folders = null;
        ready = null;
        stopping = false;
    }

    private:

    /// Size and time of a file, to tell if it changed.
    struct Stamp
    {
        bool exists;    /// file is there
        ulong size;     /// in bytes
        long time;      /// last write, in hnsecs
    }

    /// Watched file. Thread state under `lock`.
    struct Entry
    {
        string dir;     /// folder holding it
        string name;    /// file name in it
        Stamp stamp;    /// at the last report, or when added
        MonoTime due;   /// when a change counts if quiet until then, init if none
        Stamp seen;     /// when a check found a change, to wait for it to settle
        size_t subs;    /// FileWatch count
        bool checked;   /// change found by a check, not an event
    }

    /// Watched folder. Thread state under `lock`.
    struct Folder
    {
        size_t files;   /// watched files in it, closed by the thread at 0
        bool native;    /// native events are on
        version (WatchInotify)
            int wd = -1;    /// inotify watch
        version (WatchWindows)
            Native* handle; /// pending directory read
    }

    void delegate() nothrow wake;
    WatchOptions options;
    Mutex lock;
    Thread thread;
    FileWatch[] watches;        /// subscriptions, dispatch thread only
    Entry[string] files;        /// by full path
    Folder[string] folders;     /// by full path
    string[] ready;             /// settled changes for dispatch
    bool stopping;              /// close asked the thread to end

    /// Thread body: wait for events or the next due time, then settle.
    void run()
    {
        MonoTime nextCheck = MonoTime.currTime + options.interval;
        lock.lock();
        while (stopping == false)
        {
            syncFolders();
            MonoTime now = MonoTime.currTime;
            Duration wait = files.length ? nextCheck - now : Duration.max;
            foreach (ref Entry e; files)
                if (e.due != MonoTime.init && e.due - now < wait)
                    wait = e.due - now;
            if (wait < Duration.zero)
                wait = Duration.zero;
            lock.unlock();
            platformWait(wait); // marks under the lock
            lock.lock();

            now = MonoTime.currTime;
            if (now >= nextCheck)
            {
                check(now);
                nextCheck = now + options.interval;
            }
            if (settle(now) && wake)
            {
                lock.unlock(); // so `wake` may dispatch
                wake();
                lock.lock();
            }
        }
        lock.unlock();
    }

    /// Mark files whose stamp moved since the last report, from the timer.
    void check(MonoTime now)
    {
        foreach (string path, ref Entry e; files)
        {
            if (e.due != MonoTime.init)
                continue;
            Stamp s = stampOf(path);
            if (s == e.stamp)
                continue;
            e.seen = s;
            e.checked = true;
            e.due = now + options.settle;
        }
    }

    /// Mark `name` in folder `dir` as changed, or every file in it if null.
    void mark(string dir, const(char)[] name)
    {
        MonoTime due = MonoTime.currTime + options.settle;
        foreach (ref Entry e; files)
        {
            if (filenameCmp(e.dir, dir) != 0 || (name !is null && filenameCmp(e.name, name) != 0))
                continue;
            e.due = due;
            e.checked = false;
        }
    }

    /// Report files quiet since their due time. True if any were.
    bool settle(MonoTime now)
    {
        bool any;
        foreach (string path, ref Entry e; files)
        {
            if (e.due == MonoTime.init || e.due > now)
                continue;
            Stamp s = stampOf(path);
            if (e.checked && s != e.seen) // still being written
            {
                e.seen = s;
                e.due = now + options.settle;
                continue;
            }
            e.due = MonoTime.init;
            e.stamp = s;
            bool queued;
            foreach (string r; ready)
                queued = queued || r == path;
            if (queued == false)
                ready ~= path;
            any = true;
        }
        return any;
    }

    /// Open native watches for new folders, retry lost ones, close unused.
    void syncFolders()
    {
        string[] gone;
        foreach (string dir, ref Folder f; folders)
        {
            if (f.files == 0)
            {
                if (f.native)
                    nativeClose(dir, f);
                gone ~= dir;
            }
            else if (f.native == false && options.native)
                f.native = nativeOpen(dir, f);
        }
        foreach (string dir; gone)
            folders.remove(dir);
    }

    /// Stamp of `path`, not there if it can't be read.
    static Stamp stampOf(string path)
    {
        try
        {
            DirEntry d = DirEntry(path);
            return Stamp(true, d.size, d.timeLastModified.stdTime);
        }
        catch (Exception e)
            return Stamp.init;
    }

    version (WatchInotify)
    {
        import core.stdc.errno : EINTR, errno;
        import core.sys.linux.sys.eventfd : eventfd, eventfd_read, eventfd_t, eventfd_write,
            EFD_CLOEXEC, EFD_NONBLOCK;
        import core.sys.linux.sys.inotify;
        import core.sys.posix.poll : poll, pollfd, POLLIN;
        import core.sys.posix.unistd : read, close;
        import std.string : fromStringz, toStringz;

        int ino = -1;           /// inotify instance
        int bell = -1;          /// eventfd that wakes the thread
        string[][int] wdDirs;   /// folders by watch, more than one for aliased paths

        enum uint MASK = IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO |
            IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR;

        /// Make the inotify instance and the wake eventfd.
        void platformOpen()
        {
            if (options.native)
                ino = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
            bell = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
        }

        /// Close what platformOpen made.
        void platformClose()
        {
            if (ino >= 0)
                close(ino);
            if (bell >= 0)
                close(bell);
            ino = bell = -1;
            wdDirs = null;
        }

        /// Wake the thread.
        void nudge() nothrow
        {
            if (bell >= 0)
                eventfd_write(bell, 1);
        }

        /// Watch folder `dir`. False if it can't be.
        bool nativeOpen(string dir, ref Folder f)
        {
            if (ino < 0)
                return false;
            int wd = inotify_add_watch(ino, dir.toStringz, MASK);
            if (wd < 0)
                return false;
            f.wd = wd;
            wdDirs[wd] ~= dir;
            return true;
        }

        /// Stop watching folder `f`.
        void nativeClose(string dir, ref Folder f)
        {
            if (string[]* ds = f.wd in wdDirs)
            {
                string[] kept;
                foreach (string d; *ds)
                    if (d != dir)
                        kept ~= d;
                if (kept.length)
                    *ds = kept;
                else
                {
                    wdDirs.remove(f.wd);
                    inotify_rm_watch(ino, f.wd);
                }
            }
            f.wd = -1;
            f.native = false;
        }

        /// Wait up to `wait` for events and mark what they name.
        void platformWait(Duration wait)
        {
            pollfd[2] fds = [ pollfd(bell, POLLIN), pollfd(ino, POLLIN) ];
            int ms = wait == Duration.max ? -1 : cast(int) (wait.total!"msecs" + 1);
            if (poll(fds.ptr, ino >= 0 ? 2 : 1, ms) <= 0)
                return;
            eventfd_t n = void;
            eventfd_read(bell, &n);
            if (ino < 0)
                return;

            align(inotify_event.alignof) ubyte[4096] buf = void;
            lock.lock();
            scope (exit)
                lock.unlock();
            for (;;)
            {
                ptrdiff_t got = read(ino, buf.ptr, buf.length);
                if (got < 0 && errno == EINTR)
                    continue;
                if (got <= 0)
                    break;
                for (size_t at; at + inotify_event.sizeof <= got;)
                {
                    inotify_event* ev = cast(inotify_event*) (buf.ptr + at);
                    at += inotify_event.sizeof + ev.len;
                    if (ev.mask & IN_Q_OVERFLOW)
                    {
                        foreach (string dir, ref Folder f; folders)
                            mark(dir, null);
                        continue;
                    }
                    string[]* ds = ev.wd in wdDirs;
                    if (ds is null)
                        continue;
                    const(char)[] name = ev.len ? fromStringz(ev.name.ptr) : null;
                    foreach (string dir; *ds)
                        mark(dir, name);
                    // Folder gone or moved: drop the watch, the timer retries the path.
                    if (ev.mask & (IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF))
                    {
                        string[] dirs = *ds;
                        if ((ev.mask & IN_IGNORED) == 0)
                            inotify_rm_watch(ino, ev.wd);
                        wdDirs.remove(ev.wd);
                        foreach (string dir; dirs)
                            if (Folder* f = dir in folders)
                            {
                                f.wd = -1;
                                f.native = false;
                            }
                    }
                }
            }
        }
    }
    else version (WatchWindows)
    {
        import core.sys.windows.windows;
        import std.utf : toUTF16z, toUTF8;

        /// Directory read in flight.
        struct Native
        {
            HANDLE dir;
            OVERLAPPED ov;
            align(DWORD.alignof) ubyte[16_384] buf; // NOTE: Network shares fail past 64 KiB.
        }

        HANDLE bell;    /// event that wakes the thread

        /// Most folders waited on, the rest only checked on the timer.
        enum size_t MOST = MAXIMUM_WAIT_OBJECTS - 1;

        /// Make the wake event.
        void platformOpen()
        {
            bell = CreateEventW(null, FALSE, FALSE, null);
        }

        /// Close every handle.
        void platformClose()
        {
            foreach (string dir, ref Folder f; folders)
                if (f.native)
                    nativeClose(dir, f);
            if (bell)
                CloseHandle(bell);
            bell = null;
        }

        /// Wake the thread.
        void nudge() nothrow
        {
            if (bell)
                SetEvent(bell);
        }

        /// Start reading changes of `dir`. False if it can't be.
        bool nativeOpen(string dir, ref Folder f)
        {
            size_t open;
            foreach (ref Folder o; folders)
                open += o.native;
            if (open >= MOST)
                return false;
            HANDLE h = CreateFileW(dir.toUTF16z, FILE_LIST_DIRECTORY,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, null);
            if (h == INVALID_HANDLE_VALUE)
                return false;
            Native* n = new Native;
            n.dir = h;
            n.ov.hEvent = CreateEventW(null, TRUE, FALSE, null);
            f.handle = n;
            if (issue(n))
                return true;
            nativeClose(dir, f);
            return false;
        }

        /// Ask for the next changes of `n`. False on failure.
        static bool issue(Native* n)
        {
            ResetEvent(n.ov.hEvent);
            enum DWORD what = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE |
                FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_CREATION;
            return ReadDirectoryChangesW(n.dir, n.buf.ptr, cast(DWORD) n.buf.length, FALSE, what, null, &n.ov, null) != 0;
        }

        /// Cancel the read of `f` and close its handles.
        void nativeClose(string dir, ref Folder f)
        {
            if (Native* n = f.handle)
            {
                DWORD got;
                CancelIo(n.dir); // reads were issued by this thread
                GetOverlappedResult(n.dir, &n.ov, &got, TRUE);
                CloseHandle(n.ov.hEvent);
                CloseHandle(n.dir);
            }
            f.handle = null;
            f.native = false;
        }

        /// Wait up to `wait` for changes and mark what they name.
        void platformWait(Duration wait)
        {
            HANDLE[MAXIMUM_WAIT_OBJECTS] hs = void;
            DWORD count = 1;
            hs[0] = bell;
            lock.lock();
            foreach (ref Folder f; folders)
                if (f.native && count < hs.length)
                    hs[count++] = f.handle.ov.hEvent;
            lock.unlock();
            DWORD ms = wait == Duration.max ? INFINITE : cast(DWORD) (wait.total!"msecs" + 1);
            DWORD r = WaitForMultipleObjects(count, hs.ptr, FALSE, ms);
            if (r == WAIT_TIMEOUT || r == WAIT_FAILED)
                return;

            lock.lock();
            scope (exit)
                lock.unlock();
            foreach (string dir, ref Folder f; folders)
            {
                if (f.native == false)
                    continue;
                Native* n = f.handle;
                DWORD got;
                if (GetOverlappedResult(n.dir, &n.ov, &got, FALSE) == 0)
                {
                    if (GetLastError() == ERROR_IO_INCOMPLETE)
                        continue;
                    mark(dir, null); // folder gone, the timer retries the path
                    nativeClose(dir, f);
                    continue;
                }
                if (got == 0) // too many to tell apart
                    mark(dir, null);
                for (size_t at; got && at + FILE_NOTIFY_INFORMATION.sizeof <= got;)
                {
                    FILE_NOTIFY_INFORMATION* fi = cast(FILE_NOTIFY_INFORMATION*) (n.buf.ptr + at);
                    const(wchar)[] name = fi.FileName[0 .. fi.FileNameLength / wchar.sizeof];
                    mark(dir, toUTF8(name));
                    if (fi.NextEntryOffset == 0)
                        break;
                    at += fi.NextEntryOffset;
                }
                if (issue(n) == false)
                {
                    mark(dir, null);
                    nativeClose(dir, f);
                }
            }
        }
    }
    else
    {
        import core.sync.semaphore : Semaphore;

        Semaphore bell; /// wakes the thread

        /// Make the wake semaphore.
        void platformOpen()
        {
            bell = new Semaphore;
        }

        /// Nothing to close.
        void platformClose()
        {
        }

        /// Wake the thread.
        void nudge() nothrow
        {
            if (bell)
            {
                try
                    bell.notify();
                catch (Exception e)
                {
                }
            }
        }

        /// No native events here.
        bool nativeOpen(string dir, ref Folder f)
        {
            return false;
        }

        /// Ditto.
        void nativeClose(string dir, ref Folder f)
        {
        }

        /// Wait up to `wait` or a nudge.
        void platformWait(Duration wait)
        {
            if (wait == Duration.max)
                bell.wait();
            else
                bell.wait(wait);
        }
    }
}

version (unittest)
{
    import core.atomic : atomicLoad, atomicOp;
    import core.time : hours;
    import std.datetime.systime : Clock, SysTime;
    import std.file : exists, mkdirRecurse, remove, rename, rmdirRecurse, setTimes, tempDir, write;
    import std.path : buildPath;

    /// Dispatch `w` until `seen` reaches `want` or a few seconds pass.
    private bool waitFor(FileWatcher w, ref int seen, int want)
    {
        MonoTime end = MonoTime.currTime + 5.seconds;
        while (seen < want && MonoTime.currTime < end)
        {
            w.dispatch();
            Thread.sleep(5.msecs);
        }
        return seen >= want;
    }

    /// Time `n` hours ago, so each write gets a time of its own.
    private SysTime past(int n)
    {
        return Clock.currTime - (10 - n).hours;
    }

    /// Settle long enough that no change is pending.
    private void quiet(FileWatcher w)
    {
        Thread.sleep(300.msecs);
        w.dispatch();
    }
}

// Writes, rename saves, deletes and files made later. Natively, then by file
// times alone.
unittest
{
    foreach (bool native; [ true, false ])
    {
        string dir = buildPath(tempDir(), native ? "vddhx-watch-native" : "vddhx-watch-check");
        mkdirRecurse(dir);
        scope (exit)
            rmdirRecurse(dir);
        string a = buildPath(dir, "a.txt");
        string b = buildPath(dir, "b.txt");
        write(a, "one");

        shared int woken;
        FileWatcher w = new FileWatcher(() nothrow { atomicOp!"+="(woken, 1); },
            WatchOptions(100.msecs, 50.msecs, native));
        scope (exit)
            w.close();
        int seenA, seenB;
        string got;
        FileWatch wa = w.add(a, (string p) { ++seenA; got = p; });
        FileWatch wb = w.add(b, (string p) { ++seenB; });
        Thread.sleep(50.msecs); // folder watch opens on the thread

        // NOTE: Changing times keeps coarse file systems from hiding the write.
        write(a, "two");
        setTimes(a, past(1), past(1));
        assert(waitFor(w, seenA, 1), "write");
        assert(got == wa.path && seenB == 0);
        assert(atomicLoad(woken) > 0);

        string tmp = buildPath(dir, ".a.txt.tmp");
        write(tmp, "three");
        setTimes(tmp, past(2), past(2));
        rename(tmp, a);
        assert(waitFor(w, seenA, 2), "rename over");
        quiet(w);
        assert(seenA == 2, "a burst counts once");

        write(b, "made later");
        assert(waitFor(w, seenB, 1), "made later");

        remove(b);
        assert(waitFor(w, seenB, 2), "deleted");

        // Two watches on one file both run, a removed one doesn't.
        int seenA2;
        FileWatch wa2 = w.add(a, (string p) { ++seenA2; });
        w.remove(wa);
        w.remove(wa); // twice
        write(a, "four");
        setTimes(a, past(3), past(3));
        assert(waitFor(w, seenA2, 1), "second watch");
        quiet(w);
        assert(seenA == 2);
        w.remove(wa2);
        w.remove(wb);
    }
}

// A watch on a file in a folder made later, then the folder gone.
unittest
{
    string dir = buildPath(tempDir(), "vddhx-watch-later");
    if (exists(dir))
        rmdirRecurse(dir);
    string a = buildPath(dir, "a.txt");
    FileWatcher w = new FileWatcher(null, WatchOptions(20.msecs, 50.msecs));
    scope (exit)
        w.close();
    int seen;
    w.add(a, (string p) { ++seen; });

    mkdirRecurse(dir);
    write(a, "here");
    assert(waitFor(w, seen, 1), "folder made later");
    rmdirRecurse(dir);
    assert(waitFor(w, seen, 2), "folder gone");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    write(a, "back");
    assert(waitFor(w, seen, 3), "folder back");
}
