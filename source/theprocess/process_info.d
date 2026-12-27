/** Module that provides information about running processes.
  *
  * Available only on Linux and macOS.
  **/
module theprocess.process_info;

version(linux) version = Supported;
version(OSX) version = Supported;

version(Supported):

private import core.sys.posix.sys.types: uid_t;
private import std.datetime.systime: SysTime;
private import std.typecons: Nullable, nullable;


/** Information about a running process.
  *
  * Obtained via $(LREF getProcessInfo).
  **/
struct ProcessInfo {
    int     pid;        /// Process ID
    uid_t   uid;        /// Effective user ID

    /** Time when the process was started, accurate to about a second.
      *
      * The same process gets the same value on each call, unless
      * the system clock is changed between the calls.
      **/
    SysTime startTime;
}


/** Get information about a running process by its PID.
  *
  * A PID may be reused by other process at any time after the original one
  * has exited. To notice it, compare `startTime` of two results, or check that
  * the process is not started after its PID was saved.
  *
  * On Linux, it reads `/proc`. A process that has exited, but is not reaped by its
  * parent yet, is reported on Linux and is not reported on macOS.
  *
  * Params:
  *     pid = OS-level process identifier as a raw integer.
  *
  * Returns:
  *     Information about the process, or null if there is no such process,
  *     or it is not possible to get the information. Without root, this is the
  *     case for processes of other users on macOS, and on Linux if `/proc`
  *     is mounted with option `hidepid`.
  *
  * Examples:
  * ---
  * // Send signal only to a process of expected user
  * auto info = getProcessInfo(pid);
  * if (!info.isNull && info.get.uid == user.uid)
  *     kill(pid, SIGTERM);
  * ---
  **/
@safe Nullable!ProcessInfo getProcessInfo(in int pid) {
    if (pid <= 0)
        return Nullable!ProcessInfo.init;

    version(linux)
        return readProcFS(pid);
    else
        return queryProcPidInfo(pid);
}


version(linux) {
    private @safe Nullable!ProcessInfo readProcFS(in int pid) {
        import core.time: seconds, dur;
        import std.conv: to;
        import std.file: FileException;
        import std.format: format;

        immutable dir = "/proc/%s/".format(pid);
        const(char)[] status;
        ulong ticks;
        try {
            ticks = parseStartTicks(readBytes(dir ~ "stat"));
            status = readBytes(dir ~ "status");
            // The PID could be reused between the reads, then the data belongs
            // to different processes.
            if (parseStartTicks(readBytes(dir ~ "stat")) != ticks)
                return Nullable!ProcessInfo.init;
        } catch (FileException e) {
            return Nullable!ProcessInfo.init;
        }

        // Real, effective, saved and filesystem UID
        immutable uid = fieldsAfter(status, "\nUid:")[1].to!uid_t;
        immutable boot = fieldsAfter(readBytes("/proc/stat"), "\nbtime ")[0].to!long;
        immutable hz = ticksPerSecond();
        return ProcessInfo(
            pid, uid,
            SysTime.fromUnixTime(boot)
                + seconds(ticks / hz)
                + dur!"hnsecs"(ticks % hz * 10_000_000 / hz)).nullable;
    }

    /// Time of start in clock ticks since boot, from content of `/proc/<pid>/stat`.
    private @safe ulong parseStartTicks(in char[] stat) {
        import std.array: split;
        import std.conv: to;
        import std.string: lastIndexOf;

        // The second field is the name of the program in parentheses, that may
        // contain spaces and parentheses too. The third field follows it, and
        // the time of start is the field 22.
        return stat[stat.lastIndexOf(')') + 1 .. $].split[22 - 3].to!ulong;
    }

    /// Split the rest of the line after the prefix by whitespace.
    private @safe const(char)[][] fieldsAfter(in char[] text, in string prefix) {
        import std.array: split;
        import std.string: indexOf;

        const rest = text[text.indexOf(prefix) + prefix.length .. $];
        return rest[0 .. rest.indexOf('\n')].split;
    }

    /// Read a file, that may be not a valid UTF-8: any bytes are allowed in
    /// the name of a program.
    private @trusted const(char)[] readBytes(in string path) {
        import std.file: read;

        return cast(const(char)[]) read(path);
    }

    private @trusted long ticksPerSecond() {
        import core.sys.posix.unistd: sysconf, _SC_CLK_TCK;

        return sysconf(_SC_CLK_TCK);
    }
}


version(OSX) {
    private import core.sys.posix.sys.types: gid_t;

    // Declarations from <libproc.h> and <sys/proc_info.h>
    private enum PROC_PIDTBSDINFO = 3;

    private struct proc_bsdinfo {
        uint pbi_flags;
        uint pbi_status;
        uint pbi_xstatus;
        uint pbi_pid;
        uint pbi_ppid;
        uid_t pbi_uid;
        gid_t pbi_gid;
        uid_t pbi_ruid;
        gid_t pbi_rgid;
        uid_t pbi_svuid;
        gid_t pbi_svgid;
        uint rfu_1;
        char[16] pbi_comm;
        char[32] pbi_name;
        uint pbi_nfiles;
        uint pbi_pgid;
        uint pbi_pjobc;
        uint e_tdev;
        uint e_tpgid;
        int pbi_nice;
        ulong pbi_start_tvsec;
        ulong pbi_start_tvusec;
    }

    private extern(C) int proc_pidinfo(
        int pid, int flavor, ulong arg, void* buffer, int buffersize) nothrow @nogc;

    private @trusted Nullable!ProcessInfo queryProcPidInfo(in int pid) {
        import core.time: usecs;

        proc_bsdinfo info;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, info.sizeof) != info.sizeof)
            return Nullable!ProcessInfo.init;
        return ProcessInfo(
            pid, info.pbi_uid,
            SysTime.fromUnixTime(info.pbi_start_tvsec)
                + usecs(info.pbi_start_tvusec)).nullable;
    }
}


/// Get information about own, foreign and finished processes
@safe unittest {
    import core.sys.posix.unistd: geteuid;
    import core.time: seconds;
    import std.datetime.systime: Clock;
    import std.process: spawnProcess, kill, wait;

    import unit_threaded.assertions;

    immutable before = Clock.currTime;
    auto pid = spawnProcess(["sleep", "10"]);
    immutable after = Clock.currTime;
    immutable raw_pid = pid.processID;

    auto info = getProcessInfo(raw_pid).get;
    info.pid.should == raw_pid;
    info.uid.should == geteuid();
    (info.startTime > before - 2.seconds).shouldBeTrue;
    (info.startTime < after + 2.seconds).shouldBeTrue;
    getProcessInfo(raw_pid).get.should == info;

    () @trusted { pid.kill(); }();
    pid.wait();
    getProcessInfo(raw_pid).isNull.shouldBeTrue;

    // Process of other user, unless tests are run by root
    version(linux) getProcessInfo(1).get.uid.should == 0;

    getProcessInfo(0).isNull.shouldBeTrue;
    getProcessInfo(-1).isNull.shouldBeTrue;
}


/// Name of the program must not confuse the parser
version(linux) unittest {
    import std.algorithm.searching: canFind;
    import std.conv: octal;
    import std.format: format;
    import std.file: mkdir, rmdirRecurse, setAttributes, tempDir, write;
    import std.path: buildPath;
    import std.process: Redirect, pipeProcess, wait;
    import std.uuid: randomUUID;

    import core.sys.posix.unistd: geteuid;
    import unit_threaded.assertions;

    immutable dir = tempDir.buildPath("theprocess-" ~ randomUUID.toString);
    mkdir(dir);
    scope(exit) dir.rmdirRecurse;

    // The process gets the name of the script
    immutable script = dir.buildPath("a) 1\nUid: 7 \xff");
    script.write("#!/bin/sh\necho ready\nread line\n");
    script.setAttributes(octal!755);

    auto pipes = pipeProcess([script], Redirect.stdin | Redirect.stdout);
    pipes.stdout.readln.should == "ready\n";
    readBytes("/proc/%s/stat".format(pipes.pid.processID))
        .canFind("(a) 1\nUid: 7 \xff)").shouldBeTrue;
    auto info = getProcessInfo(pipes.pid.processID).get;
    info.uid.should == geteuid();
    pipes.stdin.close();
    pipes.pid.wait();
}


/// Effective user is reported, and not the real one. Requires root.
@safe unittest {
    import core.sys.posix.unistd: geteuid, seteuid;
    import std.process: Config, kill, spawnProcess, wait;

    import unit_threaded.assertions;

    if (geteuid() != 0)
        return;

    Config config;
    config.preExecDelegate = () @trusted => seteuid(54321) == 0;
    auto pid = spawnProcess(["sleep", "10"], null, config);
    scope(exit) {
        () @trusted { pid.kill(); }();
        pid.wait();
    }
    getProcessInfo(pid.processID).get.uid.should == 54321;
}
