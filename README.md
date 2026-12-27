# The Process

This lib is designed to be able to easily run external process with complex configuration.
It uses builder pattern to configure process (args, env, workdir, etc),
thus it allows to easily use complex logic to prepare arguments and env for external process.

---

![Current status](https://img.shields.io/badge/Current%20Status-Alpha-purple)

---

[![Github Actions](https://github.com/katyukha/theprocess/actions/workflows/tests.yml/badge.svg)](https://github.com/katyukha/theprocess/actions/workflows/tests.yml?branch=master)
[![codecov](https://codecov.io/gh/katyukha/theprocess/branch/master/graph/badge.svg?token=IUXBCNSHNQ)](https://codecov.io/gh/katyukha/theprocess)
[![DUB](https://img.shields.io/dub/v/theprocess)](https://code.dlang.org/packages/theprocess)
![DUB](https://img.shields.io/dub/l/theprocess)

![Ubuntu](https://img.shields.io/badge/Ubuntu-Latest-green?logo=Ubuntu)
![Windows](https://img.shields.io/badge/Windows-Latest-green?logo=Windows)
![MacOS](https://img.shields.io/badge/MacOS-Latest-green?logo=Apple)

---

## Configuration methods

Process configuration methods come in two families:

- **`set*` / `add*`** — mutate the current instance in place and return `void`.
  Use these when you have a stored `Process` variable that you want to modify conditionally.

```d
auto runner = Process("my-program").withArgs("--base-arg");
if (condition)
    runner.addArgs("--extra-arg");  // mutates runner in place
runner.execute;
```

- **`with*` / `in*`** — return a **new** `Process` by value, leaving the original unchanged.
  Safe to use in chained expressions or when deriving variants from a shared base.

```d
// Each call returns a fresh Process; the original is never modified
auto result = Process("my-program")
    .withArgs("--verbose")
    .inWorkDir("/my/work/dir")
    .execute;
```

## Examples

Simply execute the program:

```d
auto result = Process("my-program")
    .withArgs("arg1", "arg2")
    .withEnv("MY_VAR_1", "42")
    .inWorkDir("/my/work/dir")
    .execute
    .ensureOk;  //check exit code

writefln("Result status: %s",  result.status);  // print exit code
writefln("Result output: %s", result.output);   // print output
```

Run process in background

```d
auto pid = Process("my-program")
    .withArgs("arg1", "arg2")
    .withEnv("MY_VAR_1", "42")
    .inWorkDir("/my/work/dir")
    .spawn;

// Do some other work

auto exit_code = pid.wait();
writefln("Process completed. Exit-code: %s", exit_code);
```

Limit the time of execution (Posix only)

```d
import core.time: seconds;

try {
    auto result = Process("my-program")
        .execute(timeout: 30.seconds)
        .ensureOk;
} catch (ProcessTimeoutException e) {
    // The process was killed. Processes started by it are not killed.
    writeln(e.msg);     // includes the collected output, with masked values replaced
    writeln(e.output);  // the collected output as is
}
```

By default `execute` blocks the current thread. To wait in a different way, pass a wait strategy:
`.execute(ws: MyWaitStrategy(), timeout: 30.seconds)`.
See the documentation of `isWaitStrategy` for the methods it has to provide.
A strategy for vibe.d is provided by the `theprocess:vibe` subpackage, see below.

Get data about the failed process from the exception

```d
try {
    Process("my-program")
        .withEnv("MY_VAR", "42")
        .execute
        .ensureOk(true);
} catch (ProcessStatusException e) {
    writeln(e.result.status);         // exit code
    writeln(e.result.output);         // output as is
    writeln(e.result.maskedOutput);   // output with masked values replaced by ***
    writeln(e.process.program, e.process.args, e.process.env, e.process.workdir);
}
```

`ProcessStatusException` and `ProcessTimeoutException` are derived from `ProcessException`, and
`process` is available in all of them. It is read-only: to run the process again, use
`e.process.copy.execute`. If you ask for your own type of exception, for example
`ensureOk!MyException`, then it gets only the message.
If the program cannot be started, for example because it is missing, then
`std.process.ProcessException` is thrown, which is a different type without this data.

Just few real examples from projects that use this lib:

```d
// Simply run git add command
Process("git")
    .withArgs(["add", this.dst_info.path])
    .inWorkDir(this.config.package_dir)
    .execute
    .ensureStatus;


// Run Odoo server with different args depending on configuration
auto runner = Process(venv_path.join("bin", "run-in-venv"))
    .inWorkDir(_project.project_root.toString)
    .withEnv(getServerEnv);

if (_project.odoo.server_user)
    runner.setUser(_project.odoo.server_user);

if (coverage.enable) {
    // Run server with coverage mode
    runner.addArgs(
        _project.venv.path.join("bin", "coverage").toString,
        "run",
        "--parallel-mode",
        "--omit=*/__openerp__.py,*/__manifest__.py",
        // TODO: Add --data-file option. possibly store it in CoverageOptions
    );
    if (coverage.source.length > 0)
        runner.addArgs(
            "--source=%s".format(
                coverage.source.map!(p => p.toString).join(",")),
        );
    if (coverage.include.length > 0)
        runner.addArgs(
            "--include=%s".format(
                coverage.include.map!(
                    p => p.toString ~ "/*").join(",")),
        );
}

runner.addArgs(scriptPath.toString);
runner.addArgs(options);

if (detach) {
    // If we want to run the server in background
    runner.setFlag(Config.detached);
    runner.addArgs("--logfile=%s".format(_project.odoo.logfile));
}

auto pid = runner.spawn();

if (!detach)
    std.process.wait(pid);
```


## Usage with vibe.d (Posix)

Add the `theprocess:vibe` subpackage to dependencies, and pass `VibeWaitStrategy` to `execute`
to let other fibers run while the current one waits for the process:

```d
import core.time: seconds;
import theprocess;
import theprocess.vibe;

auto result = Process("my-program")
    .execute(ws: VibeWaitStrategy(), timeout: 30.seconds)  // timeout is optional
    .ensureOk;
```

If the task is interrupted while it waits, the process is killed.
Only `execute` is supported: `wait` on the result of `spawn` or `pipe` blocks the thread.


## Keeping secrets out of logs

`Process.toString` and the default message of `ensureStatus` / `ensureOk` contain the arguments
of the process. If a password or token is passed to the process, mask it, and it will be
replaced by `***` in every text this library renders:

```d
auto result = Process("git")
    .withArgs("clone", "https://user:%s@host/repo".format(password))
    .withMasked(password)                       // mask any number of values
    .withSecretEnv("MY_TOKEN", token)           // withEnv + withMasked
    .execute
    .ensureOk(true);
// On failure the message contains: clone https://user:***@host/repo
```

Masked values are replaced in `toString`, in the messages of exceptions thrown by `Process`,
in the default message of `ensureStatus` and in the output attached to its message.
Data is not masked: `output` of `ProcessResult` and `ProcessTimeoutException`, and `args` and `env`
of the process attached to an exception. Use `maskedOutput` and `process.toString` for logs.
A message passed to `ensureStatus` explicitly is used as is.

For environment variables, `toString` contains only their names: `env: [MY_TOKEN, MY_VAR]`.
The same applies to the messages of exceptions, and to a process formatted with `%s`.
To get the values too, for example for debugging, ask for them explicitly.
Masked values are still replaced by `***`:

```d
auto process = Process("my-program")
    .withEnv("MY_VAR", "42")
    .withSecretEnv("MY_TOKEN", token);
writeln(process.toString(showEnvValues: true));
// The text contains: "MY_VAR":"42" and "MY_TOKEN":"***"
```


## Running as a different user (Posix)

On Posix systems a `Process` can be run as a different user by name or by explicit uid/gid:

```d
// Run as a named user
Process("my-program")
    .withUser("deploy")
    .execute
    .ensureOk;

// Also switch the working directory to the user's home directory
Process("my-program")
    .withUser("deploy", true)
    .execute
    .ensureOk;

// Also point HOME at the home directory of that user
Process("my-program")
    .withUser("deploy", userHomeDir: true)
    .execute
    .ensureOk;

// Also set USER and LOGNAME to the name of that user
Process("my-program")
    .withUser("deploy", userHomeDir: true, userLoginEnv: true)
    .execute
    .ensureOk;

// Or set uid/gid directly
Process("my-program")
    .withUID(1001)
    .withGID(1001)
    .execute
    .ensureOk;
```

The process also gets the supplementary groups of that user, and not the groups of the caller.
The current process itself is not changed, thus it is safe to start processes from several
threads. If the user cannot be changed (usually this requires root), then `execute`, `spawn` and
`pipe` throw `ProcessException`, and `execv` throws `ErrnoException`.

Note, that by default the environment is not changed: the environment of the process
still describes the caller, thus `HOME`, `USER` and `LOGNAME` are inherited as is.
This matches what other process libraries do, but when privileges are dropped to a
service user it usually means that everything writing to the home directory will try
to write to home directory of the caller. Use `userHomeDir` to point `HOME` at home
directory of the user the process runs as, and `userLoginEnv` to set `USER` and
`LOGNAME` to its name (`SHELL` is left as is).

## Utilities

### Checking whether a process is running

```d
import theprocess: isProcessRunning;

if (isProcessRunning(pid.processID))
    writeln("still running");
```

Works on Posix (via `kill(pid, 0)`) and Windows (via `GetExitCodeProcess`).

### Getting information about a running process

```d
import theprocess: getProcessInfo, getSystemUser;

// Send a signal only if the process belongs to the expected user
auto info = getProcessInfo(pid);
if (!info.isNull && info.get.uid == getSystemUser("odoo").get.uid)
    kill(pid, SIGTERM);
```

Works on Linux and macOS. The result contains `pid`, `uid` (effective) and `startTime` (accurate to
about a second). It is null if there is no such process, or if it cannot be inspected: without root, this is
the case for processes of other users on macOS, and on Linux if `/proc` is mounted with `hidepid`.

The same UID does not prove that it is the same process: a PID may be reused after the process has exited.
To notice it, check that `startTime` is not later than the time when the PID was saved (allow a couple of
seconds), or compare `startTime` of two results.

### Resolving a program from PATH

```d
import theprocess: resolveProgram;

auto path = resolveProgram("git");
if (!path.isNull)
    writeln("git is at: ", path.get);
```

### System user utilities (Posix)

```d
import theprocess: SystemUser, getSystemUser, getCurrentUser,
                   isCurrentUser, systemUserExists;

// Look up a user by name — returns null if not found
Nullable!SystemUser user = getSystemUser("deploy");
if (!user.isNull)
    writeln(user.get.uid, " ", user.get.homeDir);

// Get the current effective user
SystemUser me = getCurrentUser();

// Decide whether a user switch is needed
if (!isCurrentUser("deploy"))
    Process("myapp").withUser("deploy").spawn();

// Simple existence check
if (systemUserExists("postgres"))
    writeln("postgres user is present");
```

## License

This library is licensed under MPL-2.0 license
