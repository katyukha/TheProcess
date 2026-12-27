/** Module that defines the main `Process` struct and associated components.
  **/
module theprocess.process;

private import std.format;
private import std.process;
private import std.file;
private import std.stdio;
private import std.exception;
private import std.string: join;
private import std.typecons;
private import std.format: format;

version(Posix) {
    private import core.sys.posix.unistd;
    private import core.time: Duration, MonoTime;
}

private import thepath;

private import theprocess.utils;
private import theprocess.exception: ProcessException, ProcessStatusException;
version(Posix) {
    private import theprocess.exception: ProcessTimeoutException;
    private import theprocess.user_switch: prepareUserSwitch;
    private import theprocess.wait_strategy: isWaitStrategy, PollWaitStrategy;
}


/** Replace every occurrence of the masked values in the text by `***`.
  *
  * Longer values are replaced first, thus a value that contains another
  * masked value is not half revealed.
  **/
private string maskValues(in string text, in string[] masked) @safe pure {
    import std.algorithm.sorting: sort;
    import std.array: replace;

    string result = text.idup;
    foreach(value; masked.dup.sort!((a, b) => a.length > b.length))
        result = result.replace(value, "***");
    return result;
}


/** Process result, produced by 'execute' method of Process.
  **/
@safe immutable struct ProcessResult {
    /// The process that was executed to obtain this result.
    private Process _process;

    /// exit code of the process
    int status;

    /// text output of the process
    string output;

    // Do not allow to create records without params
    @disable this();

    private pure this(
            immutable Process process,
            in int status,
            in string output) nothrow {
        this._process = process;
        this.status = status;
        this.output = output.idup;
    }

    /** Configuration of the process that produced this result.
      *
      * It is read-only. To run the process again, make a copy:
      * `result.process.copy.execute`.
      **/
    const(Process) process() const { return _process; }

    /** The output with the masked values replaced by `***`
      * (see $(LREF Process.setMasked)).
      **/
    string maskedOutput() const { return _process.maskText(output); }

    /** Check if status is Ok.
      *
      * Params:
      *     expected = expected exit code. Default: 0
      *
      * Returns:
      *     True it exit status is equal to expected result, otherwise False.
      **/
    bool isOk(in int expected=0) const { return this.status == expected; }

    /** Check if status is not Ok.
      *
      * Params:
      *     expected = expected successfule exit code. Default: 0
      *
      * Returns:
      *     True it exit status is NOT equal to expected result, otherwise False.
      **/
    bool isNotOk(in int expected=0) const { return !isOk(expected); }

    /** Ensure that program exited with expected exit code.
      *
      * By default, throws $(REF ProcessStatusException, theprocess, exception),
      * that is a `ProcessException` with this result attached.
      * If other type of exception is requested, then only the message
      * is passed to it.
      *
      * Params:
      *     msg = message to throw in exception in case of check failure
      *     add_output = if set to True, then output of command will be attached
      *         to message on failure. The values masked on the process
      *         (see $(LREF Process.setMasked)) are replaced by `***` in the
      *         attached output.
      *     expected = expected exit-code, if differ, then
      *         exception will be thrown.
      **/
    auto ref ensureStatus(E : Throwable = ProcessException)(
            in string msg, in bool add_output, in int expected=0) const {
        if (isNotOk(expected)) {
            immutable text = add_output ? msg ~ "\nOutput: " ~ maskedOutput : msg;
            static if (is(ProcessStatusException : E))
                throw new ProcessStatusException(text, this);
            else
                enforce!E(false, text);
        }
        return this;
    }

    /// ditto
    auto ref ensureStatus(E : Throwable = ProcessException)(
            in string msg, in int expected=0) const {
        return ensureStatus!E(
            msg,
            false,
            expected);
    }

    /// ditto
    auto ref ensureStatus(E : Throwable = ProcessException)(in bool add_output, in int expected=0) const {
        return ensureStatus!E(
            "%s failed! Expected exit-code %s, got %s.".format(
                _process.describeCommand, expected, status),
            add_output,
            expected);
    }

    /// ditto
    auto ref ensureStatus(E : Throwable = ProcessException)(in int expected=0) const {
        return ensureStatus!E(false, expected);
    }

    /// ditto
    alias ensureOk = ensureStatus;

}


/** This struct is used to prepare configuration for process and run it.
  *
  * The following methods of running a process are supported:
  *
  * - execute: run process and catch its output and exit code.
  * - spawn: spawn the process in background, and optionally pipe its output.
  * - pipe: spawn the process and attach configurable pipes to catch output.
  *
  * The configuration of a process can be done like so:
  *
  * 1. Create the `Process` instance specifying the program to run.
  * 2. Apply your desired configuration (args, env, workDir)
  *    via calls to one of the corresponding methods.
  * 3. Run one of `execute`, `spawn` or `pipe` methods, that will actually
  *    start the process.
  *
  * Configuration methods come in two families with distinct semantics:
  *
  * - `set*` / `add*` methods mutate the current instance in place and return
  *   `void`, making them suitable for conditional modification of an
  *   already-stored `Process` variable.
  * - `with*` / `in*` methods return a new `Process` by value, leaving the
  *   original unchanged, making them safe to use in chained expressions.
  *   Most `set*` / `add*` method has a `with*` counterpart:
  *   `addArgs` ↔ `withArgs`,
  *   `setWorkDir` ↔ `inWorkDir`, `setEnv` ↔ `withEnv`, etc.
  *
  * Examples:
  * ---
  * // It is possible to run process in following way:
  * auto result = Process("my-program")
  *         .withArgs("--verbose", "--help")
  *         .withEnv("MY_ENV_VAR", "MY_VALUE")
  *         .inWorkDir("my/working/directory")
  *         .execute()
  *         .ensureStatus!MyException("My error message on failure");
  * writeln(result.output);
  * ---
  * ---
  * // Also, in Posix system it is possible to run command as different user:
  * auto result = Process("my-program")
  *         .withUser("bob")
  *         .execute()
  *         .ensureStatus!MyException("My error message on failure");
  * writeln(result.output);
  * ---
  **/
@safe struct Process {
    private string _program;
    private string[] _args;
    private string[string] _env=null;
    private string _workdir=null;
    private string[] _masked;
    private std.process.Config _config=std.process.Config.none;

    version(Posix) {
        /// User and group to run process with
        private Nullable!uid_t _uid;
        private Nullable!gid_t _gid;

        /// Login of the user set via setUser. Several users may share one UID,
        /// thus UID is not enough to find groups of the user.
        private string _username;
    }

    /** Create new Process instance to run specified program.
      *
      * Params:
      *     program = name of program to run or path of program to run
      **/
    this(in string program) {
        _program = program.idup;
    }

    /// ditto
    this(in Path program) {
        _program = program.toAbsolute.toString;
    }

    /** Copy the process configuration. Could be useful when needed to run
      * command multipe times with slightly different configuration.
      * Returns new instance of process.
      **/
    Process copy() const {
        Process res = Process(this._program);

        res._config = this._config;

        if (this._args)
            res.setArgs(this._args);
        if (this._env)
            res.setEnv(this._env);
        if (this._workdir)
            res.setWorkDir(this._workdir);
        if (this._masked)
            res.setMasked(this._masked);

        version(Posix) {
            res._uid = this._uid;
            res._gid = this._gid;
            res._username = this._username;
        }
        return res;
    }

    /// Ensure that copy, setArgs, addArgs, and withArgs work correctly
    unittest {
        import unit_threaded.assertions;

        auto p = Process("some-test-program").withArgs("arg1", "arg2");
        p._args.should == ["arg1", "arg2"];

        // setArgs mutates in place (void return)
        p.setArgs("arg3", "arg4");
        p._args.should == ["arg3", "arg4"];

        // addArgs mutates in place (void return)
        p.addArgs("arg4b");
        p._args.should == ["arg3", "arg4", "arg4b"];

        // withArgs returns a new Process with args appended, without modifying the original
        auto p2 = p.withArgs("arg5", "arg6");
        p2._args.should == ["arg3", "arg4", "arg4b", "arg5", "arg6"];
        p._args.should == ["arg3", "arg4", "arg4b"];

        // withArgs on a fresh process works as expected (append to empty = set)
        auto p3 = Process("other-program").withArgs("arg7");
        p3._args.should == ["arg7"];
    }

    /// Program to run
    string program() const { return _program; }

    /// Arguments of the program. The masked values are not replaced.
    const(string[]) args() const { return _args; }

    /** Environment variables configured for the process, without the ones
      * inherited from the current process. The masked values are not replaced.
      **/
    const(string[string]) env() const { return _env; }

    /// Working directory. It is empty if not configured.
    string workdir() const { return _workdir; }

    /// Replace the masked values in the text by `***`.
    package string maskText(in string text) const {
        return maskValues(text, _masked);
    }

    /// Describe program and its args for messages, masked values are replaced.
    private string describeCommand() const {
        import std.algorithm.iteration: map;

        // Formatting of the array escapes quotes and backslashes, and the
        // masked value is not found after that, thus args are masked before.
        return "Program %s with args %s".format(
            maskText(_program), _args.map!(a => maskText(a)));
    }

    /// Build result of this process.
    private ProcessResult makeResult(in int status, in string output) const {
        // The copy is not referenced from anywhere else.
        return ProcessResult(
            () @trusted { return cast(immutable) this.copy(); }(),
            status, output);
    }

    /** Return string representation of process to be started.
      *
      * By default, only names of the configured environment variables are
      * included, because the values often contain secrets. Thus the values never
      * appear in the messages of exceptions, or when the process is formatted
      * with `%s`.
      *
      * The masked values (see $(LREF Process.setMasked)) are replaced
      * by `***` in any case.
      *
      * Params:
      *     showEnvValues = if set to True, then values of the environment
      *         variables are included too.
      **/
    string toString(in bool showEnvValues=false) const {
        import std.algorithm.sorting: sort;
        import std.array: array;

        string env;
        if (showEnvValues) {
            // Formatting of the array escapes quotes and backslashes, and the
            // masked value is not found after that, thus mask values before.
            string[string] shown;
            foreach(i; _env.byKeyValue)
                shown[i.key] = maskText(i.value);
            env = "%s".format(shown);
        } else {
            env = "[%s]".format(_env.byKey.array.sort.join(", "));
        }
        return maskText(
            "Program: %s, args: %s, env: %s, workdir: %s".format(
                _program, _args.join(" "), env, _workdir));
    }

    /** Set arguments for the process
      *
      * Note, replaces currently configured args for the process with provided args
      *
      * Params:
      *     args = array of arguments to run program with
      **/
    void setArgs(in string[] args...) {
        _args = args.dup;
    }

    /** Return a new Process with the provided arguments appended,
      * leaving the original unchanged.
      *
      * This is the non-mutating counterpart of addArgs.
      * Can be called multiple times to progressively build up arguments.
      **/
    Process withArgs(in string[] args...) const {
        auto result = this.copy();
        result.addArgs(args);
        return result;
    }

    /** Add arguments to the process.
      *
      * This could be used if you do not know all the arguments for program
      * to run at single point, and you need to add it conditionally.
      *
      * Params:
      *     args = array of arguments to add
      *
      * Examples:
      * ---
      * auto program = Process("my-program")
      *     .withArgs("--some-option");
      *
      * if (some condition)
      *     program.addArgs("--some-other-opt", "--verbose");
      *
      * auto result = program
      *     .execute()
      *     .ensureStatus!MyException("My error message on failure");
      * writeln(result.output);
      * ---
      **/
    void addArgs(in string[] args...) {
        _args ~= args;
    }

    /** Append a single argument, returning a new Process (non-mutating).
      * Equivalent to withArgs.
      *
      * Examples:
      * ---
      * auto git = Process("git").withArgs("--git-dir", myPath);
      * (git ~ "clone" ~ url).execute.ensureOk;
      * ---
      **/
    Process opBinary(string op)(in string arg) const if (op == "~") {
        return this.withArgs(arg);
    }

    /** Append multiple arguments, returning a new Process (non-mutating).
      * Equivalent to withArgs.
      *
      * Examples:
      * ---
      * auto git = Process("git").withArgs("--git-dir", myPath);
      * (git ~ ["clone", url]).execute.ensureOk;
      * ---
      **/
    Process opBinary(string op)(in string[] args) const if (op == "~") {
        return this.withArgs(args);
    }

    /** Append a single argument in place (mutating).
      * Equivalent to addArgs.
      **/
    void opOpAssign(string op)(in string arg) if (op == "~") {
        this.addArgs(arg);
    }

    /** Append multiple arguments in place (mutating).
      * Equivalent to addArgs.
      **/
    void opOpAssign(string op)(in string[] args) if (op == "~") {
        this.addArgs(args);
    }

    /// Ensure that ~ and ~= work correctly
    unittest {
        import unit_threaded.assertions;

        auto p = Process("git").withArgs("--git-dir", "/my/path");

        // ~ with single string returns new Process, original unchanged
        auto p2 = p ~ "clone";
        p2._args.should == ["--git-dir", "/my/path", "clone"];
        p._args.should == ["--git-dir", "/my/path"];

        // ~ with string[] returns new Process, original unchanged
        auto p3 = p ~ ["clone", "https://example.com"];
        p3._args.should == ["--git-dir", "/my/path", "clone", "https://example.com"];
        p._args.should == ["--git-dir", "/my/path"];

        // ~ chains correctly
        auto p4 = p ~ "clone" ~ "https://example.com";
        p4._args.should == ["--git-dir", "/my/path", "clone", "https://example.com"];
        p._args.should == ["--git-dir", "/my/path"];

        // ~= with single string mutates in place
        auto p5 = p.copy();
        p5 ~= "status";
        p5._args.should == ["--git-dir", "/my/path", "status"];

        // ~= with string[] mutates in place
        auto p6 = p.copy();
        p6 ~= ["log", "--oneline"];
        p6._args.should == ["--git-dir", "/my/path", "log", "--oneline"];
    }

    /** Set work directory for the process to be started
      *
      * Params:
      *     workdir = working directory path to run process in
      **/
    void setWorkDir(in string workdir) {
        _workdir = workdir.idup;
    }

    /// ditto
    void setWorkDir(in Path workdir) {
        _workdir = workdir.toString.idup;
    }

    /** Return a new Process with the working directory set to the provided
      * path, leaving the original unchanged.
      **/
    Process inWorkDir(in string workdir) const {
        auto result = this.copy();
        result.setWorkDir(workdir);
        return result;
    }

    /// ditto
    Process inWorkDir(in Path workdir) const {
        auto result = this.copy();
        result.setWorkDir(workdir);
        return result;
    }

    /** Set environemnt for the process to be started.
      * Could be called multiple times to update environment.
      *
      * Params:
      *     env = associative array to update environment to run process with.
      **/
    void setEnv(in string[string] env) {
        foreach(i; env.byKeyValue)
            _env[i.key] = i.value;
    }

    /** Set environment variable (specified by key) to provided value
      *
      * Params:
      *     key = environment variable name
      *     value = environment variable value
      **/
    void setEnv(in string key, in string value) {
        _env[key.idup] = value.idup;
    }

    /** Return a new Process with the environment updated with the provided
      * key-value pairs, leaving the original unchanged.
      **/
    Process withEnv(in string[string] env) const {
        auto result = this.copy();
        result.setEnv(env);
        return result;
    }

    /// ditto
    Process withEnv(in string key, in string value) const {
        auto result = this.copy();
        result.setEnv(key, value);
        return result;
    }

    /** Mask the provided values in every text rendered for this process.
      *
      * Use it for secrets passed to the process (passwords, tokens), to keep
      * them out of logs. Each occurrence of a masked value is replaced
      * by `***` in:
      *
      * - the result of `toString`,
      * - the messages of exceptions thrown by this process,
      * - the default message of `ProcessResult.ensureStatus`,
      * - the output attached to the message of `ProcessResult.ensureStatus`.
      *
      * Only the value is replaced, not the whole argument that contains it,
      * thus the context stays readable: `https://user:***@host/repo`.
      *
      * `ProcessResult.output` is not masked: it is the data produced by the
      * program. Use `ProcessResult.maskedOutput` to log it.
      *
      * Could be called multiple times to mask more values.
      * Empty values are ignored.
      *
      * Params:
      *     values = values to mask
      *
      * Examples:
      * ---
      * Process("git")
      *     .withArgs("clone", "https://user:%s@host/repo".format(password))
      *     .withMasked(password)
      *     .execute
      *     .ensureOk(true);
      * ---
      **/
    void setMasked(in string[] values...) {
        _masked ~= values;
    }

    /** Return a new Process with the provided values masked,
      * leaving the original unchanged.
      *
      * See $(LREF Process.setMasked) for details.
      **/
    Process withMasked(in string[] values...) const {
        auto result = this.copy();
        result.setMasked(values);
        return result;
    }

    /** Set environment variable (specified by key) to provided value,
      * and mask this value (see $(LREF Process.setMasked)).
      *
      * Params:
      *     key = environment variable name
      *     value = environment variable value, that must be kept out of logs
      **/
    void setSecretEnv(in string key, in string value) {
        setEnv(key, value);
        setMasked(value);
    }

    /** Return a new Process with the environment variable set to the
      * provided value and this value masked, leaving the original unchanged.
      **/
    Process withSecretEnv(in string key, in string value) const {
        auto result = this.copy();
        result.setSecretEnv(key, value);
        return result;
    }

    /// Ensure that values of environment variables are shown only on request
    unittest {
        import unit_threaded.assertions;

        auto p = Process("prog")
            .withEnv(["VAR_C": "val-c", "VAR_A": "val-a", "VAR_B": "val-b"]);
        p.toString.should ==
            "Program: prog, args: , env: [VAR_A, VAR_B, VAR_C], workdir: ";
        "%s".format(p).should == p.toString;

        Process("prog").withEnv("MY_VAR", "42")
            .toString(showEnvValues: true).should ==
                `Program: prog, args: , env: ["MY_VAR":"42"], workdir: `;
    }

    /// Ensure that masked values do not appear in text representation
    unittest {
        import unit_threaded.assertions;

        auto p = Process("git")
            .withArgs("clone", "https://user:s3cret@host/repo")
            .withMasked("s3cret")
            .withSecretEnv("GIT_TOKEN", "t0ken");

        p.toString(showEnvValues: true).should ==
            `Program: git, args: clone https://user:***@host/repo, ` ~
            `env: ["GIT_TOKEN":"***"], workdir: `;

        // The process itself still gets the real values
        p._args.should == ["clone", "https://user:s3cret@host/repo"];
        p._env.should == ["GIT_TOKEN": "t0ken"];

        // Masks survive derivation of new process
        (p ~ "--depth=1").toString(showEnvValues: true).should ==
            `Program: git, args: clone https://user:***@host/repo --depth=1, ` ~
            `env: ["GIT_TOKEN":"***"], workdir: `;

        // A value that contains another masked value is masked as a whole,
        // whatever the order the values were masked in.
        Process("prog")
            .withArgs("pass-and-more", "pass")
            .withMasked("pass", "pass-and-more")
            .toString.should == "Program: prog, args: *** ***, env: [], workdir: ";

        // Values that are escaped when formatted are masked too
        Process("prog")
            .withSecretEnv("TOKEN", `a"b\c`)
            .toString(showEnvValues: true).should ==
                `Program: prog, args: , env: ["TOKEN":"***"], workdir: `;
        Process("prog").withArgs(`a"b\c`).withMasked(`a"b\c`)
            .makeResult(1, "")
            .ensureOk.shouldThrow!ProcessException.msg.should ==
                `Program prog with args ["***"] failed! Expected exit-code 0, got 1.`;
    }

    /** Run process with new environment
      * (do not inherit environment variables from parent process)
      **/
    void setNewEnv() {
        _config.flags |= std.process.Config.Flags.newEnv;
    }

    /** Return a new Process configured to start with a fresh environment
      * (not inheriting parent environment variables), leaving the original
      * unchanged.
      **/
    Process withNewEnv() const {
        auto result = this.copy();
        result.setNewEnv();
        return result;
    }

    /** Set process configuration
      *
      * On Posix, `preExecFunction` and `preExecDelegate` of the config
      * are called before the change of the user (see `setUser`), thus they run
      * with permissions of the current process. They are ignored by `execv`.
      **/
    void setConfig(in std.process.Config config) {
        _config = config;
    }

    /** Return a new Process with the process configuration set to the
      * provided value, leaving the original unchanged.
      **/
    Process withConfig(in std.process.Config config) const {
        auto result = this.copy();
        result.setConfig(config);
        return result;
    }

    /** Set configuration flag for process to be started
      **/
    void setFlag(in std.process.Config.Flags flag) {
        _config.flags |= flag;
    }

    /// ditto
    void setFlag(in std.process.Config flags) {
        _config |= flags;
    }

    /** Return a new Process with the given configuration flag set,
      * leaving the original unchanged.
      **/
    Process withFlag(in std.process.Config.Flags flag) const {
        auto result = this.copy();
        result.setFlag(flag);
        return result;
    }

    /// ditto
    Process withFlag(in std.process.Config flags) const {
        auto result = this.copy();
        result.setFlag(flags);
        return result;
    }

    /** Apply Config.stderrPassThrough flag.
      * With this flag, stderr will not be captured,
      * but instead directly passed to console or terminal.
      **/
    void setStderrPassThrough() {
        setFlag(std.process.Config.stderrPassThrough);
    }

    /** Return a new Process with Config.stderrPassThrough set,
      * leaving the original unchanged.
      **/
    Process withStderrPassThrough() const {
        return withFlag(std.process.Config.stderrPassThrough);
    }

    /** Set UID to run process with
      *
      * If UID differs from the current one, then supplementary groups of the
      * process are set to the groups of this user. GID is not changed,
      * use `setGID` to change it.
      *
      * Params:
      *     uid = UID (id of system user) to run process with
      *
      * Returns:
      *     reference to this (process instance)
      *
      **/
    version(Posix) void setUID(in uid_t uid) {
        _uid = uid;
        _username = null;
    }

    /** Return a new Process configured to run with the given UID,
      * leaving the original unchanged.
      **/
    version(Posix) Process withUID(in uid_t uid) const {
        auto result = this.copy();
        result.setUID(uid);
        return result;
    }

    /** Set GID to run process with
      *
      * If only GID is set, and it differs from the current one, then it becomes
      * the only group of the process.
      *
      * Params:
      *     gid = GID (id of system group) to run process with
      *
      * Returns:
      *     reference to this (process instance)
      *
      **/
    version(Posix) void setGID(in gid_t gid) {
        _gid = gid;
    }

    /** Return a new Process configured to run with the given GID,
      * leaving the original unchanged.
      **/
    version(Posix) Process withGID(in gid_t gid) const {
        auto result = this.copy();
        result.setGID(gid);
        return result;
    }

    /** Run process as specified user
      *
      * If this method applied, then the UID and GID to run process with
      * will be taked from record in passwd database.
      * The supplementary groups are set to the groups of that user.
      *
      * The user is changed in the started process only, thus it is safe to
      * start processes from several threads. If it cannot be changed (usually
      * this requires root), then `execute`, `spawn` and `pipe` throw
      * `ProcessException`, and `execv` throws `ErrnoException`.
      * If process already runs as that user, then nothing is changed.
      *
      * Note, that only UID and GID are changed by default: the environment
      * of the process still describes the caller. In particular `HOME`,
      * `USER` and `LOGNAME` are inherited as is, thus the process runs as
      * one user, but its environment points at another one. This is what
      * other process libraries do too, but it is rarely what is needed when
      * privileges are dropped to a service user, because everything that
      * writes to the home directory will try to write to home directory of
      * the caller. Pass `userHomeDir` to point `HOME` at home directory of
      * the user the process runs as.
      *
      * The home directory is taken from the passwd database as is, the same
      * way `su` and `sudo -H` do it. It is not checked for existence: note
      * that `adduser --system` uses `/nonexistent` as home directory by
      * default, thus it is up to the caller to ensure that home directory of
      * the user is usable.
      *
      * In the same way, programs that take the name of the user from the
      * environment (for example `getpass.getuser` in Python) see the caller
      * instead of the user the process runs as. Pass `userLoginEnv` to set
      * `USER` and `LOGNAME` to the name of that user. `SHELL` is left as is:
      * the login shell of a service user is usually `nologin`, and it would
      * break the programs that run `$SHELL`.
      *
      * `HOME`, `USER` and `LOGNAME` are applied in the same way as any other
      * environment variable, thus an explicit `setEnv` applied later wins.
      *
      * Params:
      *     username = login of user to run process as
      *     userWorkDir = if set, run the process in home directory of that
      *         user, instead of the working directory of the caller.
      *     userHomeDir = if set, point `HOME` of the process at home
      *         directory of that user, instead of inheriting `HOME` of the
      *         caller.
      *     userLoginEnv = if set, set `USER` and `LOGNAME` of the process
      *         to the name of that user, instead of inheriting them from
      *         the caller.
      **/
    version(Posix) void setUser(
            in string username,
            in bool userWorkDir=false,
            in bool userHomeDir=false,
            in bool userLoginEnv=false) @trusted {
        auto user = getSystemUser(username);
        if (user.isNull)
            throw new ProcessException(
                "User %s does not exist".format(username), this.copy());

        _uid = user.get.uid;
        _gid = user.get.gid;
        _username = user.get.name;

        if (userWorkDir)
            _workdir = user.get.homeDir;

        if (userHomeDir)
            _env["HOME"] = user.get.homeDir;

        if (userLoginEnv) {
            _env["USER"] = user.get.name;
            _env["LOGNAME"] = user.get.name;
        }
    }

    /** Return a new Process configured to run as the given user,
      * leaving the original unchanged.
      *
      * See $(LREF Process.setUser) for the meaning of the parameters.
      **/
    version(Posix) Process withUser(
            in string username,
            in bool userWorkDir=false,
            in bool userHomeDir=false,
            in bool userLoginEnv=false) @trusted const {
        auto result = this.copy();
        result.setUser(username, userWorkDir, userHomeDir, userLoginEnv);
        return result;
    }

    /** Call `start` with the config to be used to start the process.
      *
      * On Posix, this config changes the user in the child process.
      * The current process is not changed, because its user is shared by all
      * the threads.
      **/
    private T startWithConfig(T)(
            scope T delegate(std.process.Config config) @safe start) {
        version(Posix) {
            const userSwitch = prepareUserSwitch(_uid, _gid, _username);
            if (!userSwitch.isNull) {
                const target = userSwitch.get;
                auto userHook = _config.preExecDelegate;

                std.process.Config config = _config;
                config.preExecDelegate = () @safe nothrow @nogc {
                    if (userHook !is null && !userHook())
                        return false;
                    return target.apply();
                };

                try
                    return start(config);
                catch (std.process.ProcessException e) {
                    import std.algorithm.searching: canFind;

                    // Phobos does not provide other way to distinguish
                    // failed hook from, for example, missing program.
                    if (!e.msg.canFind("preExecDelegate"))
                        throw e;
                    immutable hasHook = _config.preExecFunction !is null
                        || userHook !is null;
                    throw new ProcessException(
                        "%s (uid: %s, gid: %s) before starting process: %s. %s".format(
                            hasHook ?
                                "Pre-exec hook failed, or cannot change user" :
                                "Cannot change user",
                            _uid, _gid, e.msg, this.toString),
                        this.copy(),
                        e);
                }
            }
        }
        return start(_config);
    }

    /** Execute the configured process and capture output.
      *
      * Params:
      *     max_output = max size of output to capture.
      *
      * Returns:
      *     ProcessResult instance that contains output and exit-code
      *     of program
      *
      **/
    auto execute(in size_t max_output=size_t.max) {
        auto res = startWithConfig((std.process.Config config) => std.process.execute(
            [_program] ~ _args,
            _env,
            config,
            max_output,
            _workdir));
        return makeResult(res.status, res.output);
    }

    /** Execute the configured process and capture output,
      * but kill the process if it does not complete in time.
      *
      * Only the process itself is killed (via SIGKILL), the processes started
      * by it are not.
      *
      * Available only on Posix.
      *
      * Params:
      *     timeout = max time to wait for the process to complete.
      *     max_output = max size of output to capture.
      *     ws = defines how to wait for the process,
      *         see $(REF isWaitStrategy, theprocess, wait_strategy).
      *         By default, the current thread is blocked.
      *
      * Returns:
      *     ProcessResult instance that contains output and exit-code
      *     of program
      *
      * Throws:
      *     $(REF ProcessTimeoutException, theprocess, exception) if process
      *     did not complete in time.
      *
      * Examples:
      * ---
      * auto result = Process("my-program").execute(timeout: 30.seconds);
      * ---
      **/
    version(Posix) auto execute(
            in Duration timeout,
            in size_t max_output=size_t.max) {
        return execute(PollWaitStrategy(), timeout, max_output);
    }

    /// ditto
    version(Posix) auto execute(WS)(
            WS ws,
            in Duration timeout=Duration.max,
            in size_t max_output=size_t.max) if (isWaitStrategy!WS) {
        import core.time: msecs;
        import std.algorithm.comparison: min;
        import std.array: appender;

        immutable start = MonoTime.currTime;
        auto output = appender!string;

        auto pipes = this.pipe(
            _config.flags & std.process.Config.Flags.stderrPassThrough ?
                Redirect.stdout : Redirect.stdout | Redirect.stderrToStdout);

        bool completed = false;
        scope(exit) if (!completed) killAndReap(pipes.pid);

        Duration ensureTimeLeft() {
            immutable left = timeout - (MonoTime.currTime - start);
            if (left <= Duration.zero)
                throw new ProcessTimeoutException(
                    "%s did not complete in %s and was killed.\nOutput: %s".format(
                        describeCommand, timeout, maskText(output[])),
                    this.copy(),
                    output[]);
            return left;
        }

        // The output over the limit is still read, otherwise the process
        // could block on write to the full pipe.
        auto buffer = new ubyte[](64 * 1024);
        while (true) {
            if (!ws.waitReadable(pipes.stdout.fileno, ensureTimeLeft()))
                continue;
            const chunk = readChunk(pipes.stdout.fileno, buffer);
            if (chunk.length == 0)
                break;
            output.put(cast(const(char)[]) chunk[0 .. min($, max_output - output[].length)]);
        }

        // Closed output does not mean that process has exited.
        auto pause = 1.msecs;
        auto res = tryWait(pipes.pid);
        while (!res.terminated) {
            ws.sleep(min(pause, ensureTimeLeft()));
            pause = min(pause * 2, 16.msecs);
            res = tryWait(pipes.pid);
        }
        completed = true;

        return makeResult(res.status, output[]);
    }

    /// Read available data from fd. Returns empty slice on end of file.
    version(Posix) private static ubyte[] readChunk(
            in int fd, return scope ubyte[] buffer) @trusted {
        import core.stdc.errno: errno, EINTR;

        while (true) {
            immutable size = core.sys.posix.unistd.read(
                fd, buffer.ptr, buffer.length);
            if (size >= 0)
                return buffer[0 .. size];
            errnoEnforce(
                errno == EINTR, "Cannot read the output of the process");
        }
    }

    /// Kill the process and wait for it, to not leave a zombie.
    version(Posix) private static void killAndReap(Pid pid) @trusted {
        import core.sys.posix.signal: SIGKILL;

        std.process.kill(pid, SIGKILL);
        std.process.wait(pid);
    }

    /// Spawn process
    auto spawn(File stdin=std.stdio.stdin,
               File stdout=std.stdio.stdout,
               File stderr=std.stdio.stderr) {
        auto res = startWithConfig((std.process.Config config) => std.process.spawnProcess(
            [_program] ~ _args,
            stdin,
            stdout,
            stderr,
            _env,
            config,
            _workdir));
        return res;
    }

    /// Pipe process
    auto pipe(in Redirect redirect=Redirect.all) {
        auto res = startWithConfig((std.process.Config config) => std.process.pipeProcess(
            [_program] ~ _args,
            redirect,
            _env,
            config,
            _workdir));
        return res;
    }

    /** Replace current process by executing program as configured by
      * Process instance.
      *
      * Under the hood, this method will call $(REF execvpe, std, process) or
      * $(REF execvp, std, process).
      **/
    version(Posix) void execv() @system {
        import std.algorithm;
        import std.array;

        const userSwitch = prepareUserSwitch(_uid, _gid, _username);
        if (!userSwitch.isNull)
            errnoEnforce(
                userSwitch.get.apply(),
                "Cannot change user (uid: %s, gid: %s) before starting process: %s".format(
                    _uid, _gid, this.toString));

        // Change working directory, when needed before executing the program
        if (_workdir)
            std.file.chdir(_workdir);

        // Prepare environment variable for process
        string[string] env;
        if (_config.flags & std.process.Config.Flags.newEnv)
            env = _env;
        else {
            // If we do not need new environment, then merge parent process
            // environment with environment configured for process execution.
            env = std.process.environment.toAA;
            foreach(i; _env.byKeyValue)
                env[i.key] = i.value;
        }

        /* We call `execvpe` function, thus we have to provide environment
         * variables in format suitable for this function
         * (array of strings in format `key=value`).
         * If there is no environment required, then we just need to provide
         * empty string.
         **/
        string[] env_arr = env.byKeyValue.map!(
            (i) => "%s=%s".format(i.key, i.value)
        ).array;
        if (std.process.execvpe(_program, [_program] ~ _args, env_arr) == -1)
            throw new ProcessException(
                "Cannot exec program %s".format(this.toString), this.copy());
    }
}


// Test simple api
@safe unittest {
    import unit_threaded.assertions;

    auto process = Process("my-program")
        .withArgs("--verbose", "--help")
        .withEnv("MY_VAR", "42")
        .inWorkDir("/my/path");
    process._program.should == "my-program";
    process._args.should == ["--verbose", "--help"];
    process._env.should == ["MY_VAR": "42"];
    process._workdir.should == "/my/path";
    process.toString.should ==
        "Program: my-program, args: --verbose --help, " ~
        "env: [MY_VAR], workdir: /my/path";

    // Change some params of the process
    process.setWorkDir(Path("/some/other/path"));
    process.setEnv([
        "MY_VAR_2": "72",
    ]);
    process.addArgs("arg2", "arg3");

    // Check that changes took effect
    process._program.should == "my-program";
    process._args.should == ["--verbose", "--help", "arg2", "arg3"];
    process._env.should == ["MY_VAR": "42", "MY_VAR_2": "72"];
    process._workdir.should == "/some/other/path";
    process.toString.should ==
        "Program: my-program, args: --verbose --help arg2 arg3, " ~
        "env: [MY_VAR, MY_VAR_2], workdir: /some/other/path";
}

/// Get data about the failed process from the exception
@safe unittest {
    import unit_threaded.assertions;

    static class CustomException : Exception {
        mixin basicExceptionCtors;
    }

    auto process = Process("my-program")
        .withArgs("--token", "s3cret")
        .withSecretEnv("MY_TOKEN", "s3cret")
        .inWorkDir("/my/path");
    auto result = process.makeResult(42, "Bad token s3cret");

    // Changes of the process after run do not affect the result
    process.setEnv("MY_TOKEN", "other");
    process.setArgs("other");

    auto error = collectException!ProcessStatusException(
        result.ensureOk("My message", true));
    (error !is null).shouldBeTrue;
    error.msg.should == "My message\nOutput: Bad token ***";
    error.result.status.should == 42;
    error.result.output.should == "Bad token s3cret";
    error.result.maskedOutput.should == "Bad token ***";
    error.process.program.should == "my-program";
    error.process.args.should == ["--token", "s3cret"];
    error.process.env.should == ["MY_TOKEN": "s3cret"];
    error.process.workdir.should == "/my/path";

    // The process cannot be started from the exception or result by accident,
    // only via explicit copy.
    static foreach(call; ["execute()", "spawn()", "pipe()"]) {
        static assert(!__traits(compiles, mixin("error.process." ~ call)));
        static assert(!__traits(compiles, mixin("result.process." ~ call)));
        static assert(__traits(compiles, mixin("error.process.copy." ~ call)));
    }

    // Exception of custom type gets only the message
    result.ensureOk!CustomException("My message")
        .shouldThrowWithMessage!CustomException("My message");
}

/// Test simple execution of the script
@safe unittest {
    import std.string;
    import std.ascii : newline;

    import unit_threaded.assertions;

    auto temp_root = createTempPath();
    scope(exit) temp_root.remove();

    version(Posix) {
        import std.conv: octal;
        auto script_path = temp_root.join("test-script.sh");
        script_path.writeFile(
            "#!" ~ nativeShell ~ newline ~
            `echo "Test out: $1 $2"` ~ newline);
        // Add permission to run this script
        script_path.setAttributes(octal!755);
    } else version(Windows) {
        auto script_path = temp_root.join("test-script.cmd");
        script_path.writeFile(
            "@echo off" ~ newline ~
            "echo Test out: %1 %2" ~ newline);
    }

    // Test the case when process executes fine
    auto result = Process(script_path)
        .withArgs("Hello", "World", "test")
        .execute
        .ensureOk;
    result.status.should == 0;
    result.output.chomp.should == "Test out: Hello World";
    result.isOk.shouldBeTrue;
    result.isNotOk.shouldBeFalse;
    // When we expect different successful exit-code
    result.isOk(42).shouldBeFalse;
    result.isNotOk(42).shouldBeTrue;
    result.ensureOk(42).shouldThrow!ProcessException;
}

/// Test simple execution of the script that handles environment variables
@safe unittest {
    import std.string;
    import std.ascii : newline;

    import unit_threaded.assertions;

    auto temp_root = createTempPath();
    scope(exit) temp_root.remove();

    /* Do similar trick as in Phobos for portable newline output
     *
     * To avoid printing the newline characters, we use the echo|set trick on
     * Windows, and printf on POSIX (neither echo -n nor echo \c are portable).
     */
    version(Posix) {
        import std.conv: octal;
        auto script_path = temp_root.join("test-script.sh");
        script_path.writeFile(
            "#!" ~ nativeShell ~ newline ~
            `printf "Test out: $1 $2, $MY_PARAM_1 $MY_PARAM_2"` ~ newline);
        // Add permission to run this script
        script_path.setAttributes(octal!755);
    } else version(Windows) {
        auto script_path = temp_root.join("test-script.cmd");
        script_path.writeFile(
            `@echo off` ~ newline ~
            `echo|set /p DUMMY="Test out: %1 %2, %MY_PARAM_1% %MY_PARAM_2%"` ~ newline);
    }

    // Test the case when process executes fine
    auto result = Process(script_path)
        .withArgs("Hello")
        .withArgs("World")
        .withEnv("MY_PARAM_1", "the")
        .withEnv("MY_PARAM_2", "Void")
        .execute
        .ensureOk;
    result.status.should == 0;
    result.output.chomp.should == "Test out: Hello World, the Void";
    result.isOk.shouldBeTrue;
    result.isNotOk.shouldBeFalse;
    // When we expect different successful exit-code
    result.isOk(42).shouldBeFalse;
    result.isNotOk(42).shouldBeTrue;

    // Ensure that status is ok, if not ok, then raise error
    result.ensureOk(42).shouldThrow!ProcessException;

    // Optionally allow to print command output on failure with custom error message or with standard one.
    result.ensureOk("Custom error message", 42).shouldThrowWithMessage!ProcessException(
        "Custom error message");
    result.ensureOk("Error message", true, 42).shouldThrowWithMessage!ProcessException(
        "Error message\nOutput: %s".format("Test out: Hello World, the Void"));
    result.ensureOk(true, 42).shouldThrowWithMessage!ProcessException(
        "Program %s with args %s failed! Expected exit-code %s, got %s.\nOutput: %s".format(
            result.process.program, result.process.args, 42, 0, "Test out: Hello World, the Void"));
}

/// Test simple execution of the script with user (use current user)
version(Posix) @safe unittest {
    import std.string;
    import std.ascii : newline;

    import unit_threaded.assertions;

    auto temp_root = createTempPath();
    scope(exit) temp_root.remove();

    import std.conv: octal;
    auto script_path = temp_root.join("test-script.sh");
    script_path.writeFile(
        "#!" ~ nativeShell ~ newline ~
        `echo "Test out: $1 $2"` ~ newline);
    // Add permission to run this script
    script_path.setAttributes(octal!755);

    auto username = Process("whoami").execute.ensureOk(true).output.strip;

    // Test the case when process executes fine
    auto result = Process(script_path)
        .withArgs("Hello", "World", "test")
        .withUser(username)
        .execute
        .ensureOk;
    result.status.should == 0;
    result.output.chomp.should == "Test out: Hello World";
    result.isOk.shouldBeTrue;
    result.isNotOk.shouldBeFalse;
    // When we expect different successful exit-code
    result.isOk(42).shouldBeFalse;
    result.isNotOk(42).shouldBeTrue;
    result.ensureOk(42).shouldThrow!ProcessException;
}


/// Test simple execution of the script within user's home directory
version(Posix) @safe unittest {
    import std.string;
    import std.ascii : newline;

    import unit_threaded.assertions;

    // Change current working dir to /tmp
    Path.tempDir.chdir;

    auto current_user = Process("whoami").execute.ensureOk(true).output.strip;
    auto workdir = Process("pwd")
        .withUser(current_user)
        .execute
        .ensureOk(true)
        .output.strip;

    Path(workdir).realPath.should == Path.tempDir.realPath;

    workdir = Process("pwd")
        .withUser(current_user, true)
        .execute
        .ensureOk(true)
        .output.strip;

    Path(workdir).realPath.should == Path(getCurrentUser().homeDir).realPath;
}


/// Test that HOME of the process could be set to home dir of the user
version(Posix) @safe unittest {
    import std.string;

    import unit_threaded.assertions;

    auto user = getCurrentUser();

    auto homeOf(in Process process) {
        return process
            .withArgs("-c", "echo $HOME")
            .execute
            .ensureOk(true)
            .output.strip;
    }

    // By default HOME of the caller is kept as is,
    // even if process runs as different user.
    homeOf(
        Process("sh")
            .withEnv("HOME", "/some/other/home")
            .withUser(user.name)
    ).should == "/some/other/home";

    // With userHomeDir, HOME points at home dir of the user.
    homeOf(
        Process("sh")
            .withEnv("HOME", "/some/other/home")
            .withUser(user.name, userHomeDir: true)
    ).should == user.homeDir;

    // HOME set explicitly after setting the user wins.
    homeOf(
        Process("sh")
            .withUser(user.name, userHomeDir: true)
            .withEnv("HOME", "/some/other/home")
    ).should == "/some/other/home";
}


/// Test that USER and LOGNAME of the process could be set to name of the user
version(Posix) @safe unittest {
    import std.string;

    import unit_threaded.assertions;

    auto user = getCurrentUser();

    auto loginOf(in Process process) {
        return process
            .withArgs("-c", "echo $USER:$LOGNAME")
            .execute
            .ensureOk(true)
            .output.strip;
    }

    auto caller = Process("sh")
        .withEnv("USER", "some-user")
        .withEnv("LOGNAME", "some-logname");

    // By default USER and LOGNAME of the caller are kept as is,
    // even if process runs as different user.
    loginOf(caller.withUser(user.name)).should == "some-user:some-logname";

    // With userLoginEnv, they name the user the process runs as.
    loginOf(caller.withUser(user.name, userLoginEnv: true))
        .should == user.name ~ ":" ~ user.name;
}


/// Test that masked values are kept out of the messages of failed process
@safe unittest {
    import std.string;
    import std.ascii : newline;

    import unit_threaded.assertions;

    auto temp_root = createTempPath();
    scope(exit) temp_root.remove();

    version(Posix) {
        import std.conv: octal;
        auto script_path = temp_root.join("test-script.sh");
        script_path.writeFile(
            "#!" ~ nativeShell ~ newline ~
            `printf "Test out: $1, $MY_TOKEN"` ~ newline);
        // Add permission to run this script
        script_path.setAttributes(octal!755);
    } else version(Windows) {
        auto script_path = temp_root.join("test-script.cmd");
        script_path.writeFile(
            `@echo off` ~ newline ~
            `echo|set /p DUMMY="Test out: %1, %MY_TOKEN%"` ~ newline);
    }

    auto result = Process(script_path)
        .withArgs("s3cret")
        .withMasked("s3cret")
        .withSecretEnv("MY_TOKEN", "t0ken")
        .execute;

    // The output itself is not masked
    result.output.chomp.should == "Test out: s3cret, t0ken";

    // Default message: both the args and the attached output are masked
    result.ensureOk(true, 42).shouldThrowWithMessage!ProcessException(
        "Program %s with args %s failed! Expected exit-code %s, got %s.\nOutput: %s".format(
            result.process.program, ["***"], 42, 0, "Test out: ***, ***"));

    // Custom message: the attached output is masked
    result.ensureOk("Error message", true, 42).shouldThrowWithMessage!ProcessException(
        "Error message\nOutput: Test out: ***, ***");
}


/// Test execution with timeout, when process completes in time
version(Posix) @safe unittest {
    import core.time: seconds;

    import unit_threaded.assertions;

    // Both stdout and stderr are captured
    auto result = Process("sh")
        .withArgs("-c", "echo out; echo err >&2; exit 3")
        .execute(timeout: 30.seconds);
    result.status.should == 3;
    result.output.should == "out\nerr\n";

    // Output over the limit is dropped, and does not block the process
    auto limited = Process("sh")
        .withArgs("-c", "echo start; head -c 1000000 /dev/zero; exit 4")
        .execute(timeout: 30.seconds, max_output: 5);
    limited.status.should == 4;
    limited.output.should == "start";

    // Process that closes its output keeps running
    auto silent = Process("sh")
        .withArgs("-c", "exec >&- 2>&-; sleep 0.1; exit 5")
        .execute(PollWaitStrategy());
    silent.status.should == 5;
}


/// Test that process is killed on timeout
version(Posix) @safe unittest {
    import core.time: msecs, seconds;
    import std.algorithm.searching: canFind;
    import std.conv: to;
    import std.string: split;

    import unit_threaded.assertions;

    auto runToTimeout(in string script, in size_t max_output=size_t.max) {
        immutable start = MonoTime.currTime;
        auto error = collectException!ProcessTimeoutException(
            Process("sh")
                .withArgs("-c", script)
                .withMasked("s3cret")
                .execute(timeout: 300.msecs, max_output: max_output));
        (error !is null).shouldBeTrue;
        (MonoTime.currTime - start < 5.seconds).shouldBeTrue;
        return error;
    }

    // Background process keeps the output open after the main one is killed
    auto error = runToTimeout("sleep 10 & echo $$ s3cret; wait");
    immutable pid = error.output.split[0];
    error.output.should == pid ~ " s3cret\n";
    error.msg.canFind("Output: " ~ pid ~ " ***").shouldBeTrue;
    error.msg.canFind("s3cret").shouldBeFalse;
    error.maskedOutput.should == pid ~ " ***\n";
    error.process.program.should == "sh";
    isProcessRunning(pid.to!int).shouldBeFalse;

    // Process that never stops writing
    runToTimeout("exec yes", 4).output.should == "y\ny\n";

    // Process that closed its output
    runToTimeout("exec >&- 2>&-; exec sleep 10");
}


/// Test that process is killed when wait strategy throws
version(Posix) @safe unittest {
    import core.time: seconds;
    import std.conv: to;
    import std.string: strip;

    import unit_threaded.assertions;

    static struct InterruptedStrategy {
        int* calls;

        bool waitReadable(int fd, Duration timeout) @safe {
            if (++*calls > 1)
                throw new Exception("interrupted");
            return PollWaitStrategy().waitReadable(fd, timeout);
        }
        void sleep(Duration duration) @safe {}
    }

    auto temp_root = createTempPath();
    scope(exit) temp_root.remove();
    auto pid_path = temp_root.join("pid");

    auto calls = new int;
    Process("sh")
        .withArgs("-c", `echo $$ > "$0"; echo ready; exec sleep 10`, pid_path.toString)
        .execute(InterruptedStrategy(calls), 30.seconds)
        .shouldThrowWithMessage!Exception("interrupted");
    isProcessRunning(pid_path.readFileText.strip.to!int).shouldBeFalse;
}


/// Test that pre-exec hooks of the config are called
version(Posix) @safe unittest {
    import unit_threaded.assertions;

    std.process.Config config;
    config.preExecDelegate = () => false;
    Process("true").withConfig(config).execute
        .shouldThrow!(std.process.ProcessException);
}


/// Test that process is not started when it is not possible to change user
version(Posix) @safe unittest {
    import unit_threaded.assertions;

    if (geteuid() == 0)
        return;

    auto error = collectException!ProcessException(
        Process("true").withUID(geteuid() + 1).execute);
    (error !is null).shouldBeTrue;
    error.process.program.should == "true";

    // Other errors are reported as is
    Process("some-missing-program").withUser(getCurrentUser().name).execute
        .shouldThrow!(std.process.ProcessException);
}


/// Test change of the user. Requires root.
version(Posix) @safe unittest {
    import core.time: seconds;
    import std.algorithm: sort;
    import std.array: array;
    import std.conv: to;
    import std.string: split, strip;

    import unit_threaded.assertions;

    if (geteuid() != 0)
        return;

    auto idsOf(Process process) {
        process.setArgs("-c", "id -u; id -g; id -G");
        auto output = process.execute.ensureOk(true).output;
        // Both ways to execute process have to change user
        process.execute(timeout: 30.seconds).output.should == output;
        auto ids = output.split;
        return ids[0 .. 2] ~ ids[2 .. $].sort.array;
    }

    auto nobody = getSystemUser("nobody").get;
    auto nobody_ids = [nobody.uid.to!string, nobody.gid.to!string]
        ~ Process("id").withArgs("-G", nobody.name)
            .execute.ensureOk(true).output.split.sort.array;
    idsOf(Process("sh").withUser(nobody.name)).should == nobody_ids;
    idsOf(Process("sh").withUID(nobody.uid).withGID(nobody.gid)).should == nobody_ids;

    // User that does not exist
    idsOf(Process("sh").withUID(54321).withGID(54322)).should == ["54321", "54322", "54322"];

    // Only group is changed
    idsOf(Process("sh").withGID(54322)).should == ["0", "54322", "54322"];

    // Process of the current user keeps its groups
    idsOf(Process("sh").withUser("root")).should == idsOf(Process("sh"));

    // Hooks of the config are called too, before the change of the user
    std.process.Config config;
    config.preExecDelegate = () @trusted => setgid(54322) == 0 && geteuid() == 0;
    idsOf(Process("sh").withConfig(config).withUID(54321))
        .should == ["54321", "54322", "0", "54322"];
    config.preExecDelegate = () => false;
    Process("true").withConfig(config).withUser(nobody.name).execute
        .shouldThrow!ProcessException;
}


/// Test execv
version(Posix) unittest {
    import core.sys.posix.sys.wait: waitpid;
    import std.string: split;

    import unit_threaded.assertions;

    auto temp_root = createTempPath();
    scope(exit) temp_root.remove();

    // Replace a forked copy of the current process, and return words
    // that script has written to the file "out" in its working directory.
    string[] runExecv(Process process, in string script) {
        process.setWorkDir(temp_root);
        process.setArgs("-c", script);

        immutable pid = fork();
        errnoEnforce(pid >= 0, "Cannot fork");
        if (pid == 0) {
            // The child must never return to the test runner
            try process.execv(); catch (Throwable) {}
            _exit(127);
        }
        int status;
        waitpid(pid, &status, 0).should == pid;
        status.should == 0;
        return temp_root.join("out").readFileText.split;
    }

    runExecv(
        Process("sh").withEnv("MY_VAR", "42"),
        `echo "$MY_VAR" "${PATH:+inherited}" > out`
    ).should == ["42", "inherited"];

    if (geteuid() == 0) {
        // The user has no permission to create files in this directory,
        // thus let it write to the file left by the previous run.
        import std.conv: octal;
        temp_root.join("out").setAttributes(octal!666);
        temp_root.setAttributes(octal!755);

        auto ids = runExecv(
            Process("sh").withUID(54321).withGID(54322),
            "(id -u; id -g; id -G) > out");
        ids.should == ["54321", "54322", "54322"];
    }
}
