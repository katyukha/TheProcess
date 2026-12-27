# Architecture

This document describes how `theprocess` works inside. Rules for making changes
are in [`AGENTS.md`](AGENTS.md).

## Layout

```text
theprocess
├── source/theprocess/
│   ├── package.d          public API: re-exports from the modules below
│   ├── process.d          Process, ProcessResult
│   ├── exception.d        ProcessException, ProcessStatusException, ProcessTimeoutException
│   ├── wait_strategy.d    isWaitStrategy, PollWaitStrategy (Posix)
│   ├── user_switch.d      change of the user, internal (Posix)
│   ├── process_info.d     ProcessInfo, getProcessInfo (Linux and macOS)
│   └── utils.d            program lookup, process check, system users
└── subPackages/vibe/      theprocess:vibe, VibeWaitStrategy (Posix)
```

The main package depends only on `thepath`, which provides the `Path` type for program
paths and working directories. `theprocess:vibe` depends on the main package and
`vibe-core`.

## `Process`

A `@safe struct` that holds program, args, environment, working directory, masked
values, `std.process.Config`, and on Posix the target uid, gid and username.

- **Two method families.** `set*` / `add*` change the instance in place and return
  `void`, so they cannot be chained. `with*` / `in*` are `const` and return a new
  `Process`: they call `copy()` and then the matching `set*` / `add*`.
- **`copy()`** copies field by field.
- **Merge or replace.** `setEnv` merges into the configured environment. `withArgs`
  and `addArgs` append, `setArgs` replaces. `~` and `~=` are `withArgs` and `addArgs`.

### Running

- **`execute`, `spawn`, `pipe`** call `std.process` through `startWithConfig`, which
  adds the change of the user to a copy of the config.
- **`execute` has two implementations.** Without arguments, or with `max_output` only,
  it calls `std.process.execute`. With a timeout or a wait strategy (Posix) it runs its
  own read loop on top of `pipe()`.
- **`execv`** replaces the current process. It applies the user, working directory and
  environment (including the `newEnv` flag) by itself, and then calls `execvpe`. Other
  flags and hooks of the config are not used.

### Masked values

`setMasked` and `setSecretEnv` register values that must not appear in text composed by
the library. `maskValues` replaces them by `***` in `toString`, in messages of
exceptions, in the default message of `ensureStatus` and in the output attached to it.
Data is never masked: `output` of results and exceptions, `args` and `env` of a process.
`maskedOutput` is provided next to `output`.

`toString` contains only names of the environment variables, unless it is called
with `showEnvValues: true`: a value that nobody registered as masked may be a secret too.
It is a parameter, and not a setting of `Process`, so that messages of exceptions never
contain the values.

## `ProcessResult`

A `@safe immutable struct` returned by `execute`. It keeps a copy of the `Process`. `ensureStatus` (alias `ensureOk`) has
four overloads over message, `add_output` and expected exit code, and takes the type of
the exception as a template parameter, `ProcessException` by default.

## Exceptions

`ProcessException` carries the `Process` that caused it. It is empty only if the groups of
the user cannot be read, or if the exception was created by other code.
It is `const`, as well as `ProcessResult.process`, and the methods that run a process are
not, so a process cannot be started from an exception by accident. Keep them non-`const`.
`ProcessStatusException` adds the `ProcessResult`, `ProcessTimeoutException` the partial
output. `ensureStatus` throws `ProcessStatusException` if the requested type is its base
class, as the default one is. Other types get only the message.
Errors of `std.process`, such as a missing program, are passed to the caller as is.

## Timeout and wait strategies (Posix)

`execute` owns the process and the read loop, and a strategy only defines how to wait:
`waitReadable` for output, and `sleep` between checks whether the process has exited.
Both are needed, because a process may close its output and keep running.

- Output over `max_output` is read and dropped, otherwise the process could block on
  a full pipe.
- On timeout, or if the strategy throws, the process is killed with `SIGKILL` and
  reaped. The rest of the output is not read, because processes started by the killed one
  may keep the pipe open. These processes are not killed.
- `PollWaitStrategy` blocks the thread in `poll`.
- `VibeWaitStrategy` checks the pipe with a zero timeout, and yields or sleeps in
  between. `FileDescriptorEvent` of vibe.d does not work for pipes. It yields even if data
  is ready, otherwise a process that writes constantly would starve other fibers.

## Running as another user (Posix)

`setUser` resolves the user via the passwd database, and throws `ProcessException` if there
is no such user. Its options set the working directory, `HOME`, `USER` and `LOGNAME` as
ordinary configuration, so a later `setEnv` wins.

The user is changed in the child process, because uid and gid are shared by all threads
of the parent:

1. `prepareUserSwitch` runs in the parent. It decides whether a change is needed, and
   looks up the groups of the user, which is not safe after `fork`.
2. `UserSwitch.apply` runs in the child through `Config.preExecDelegate`. It calls
   `setgroups`, `setgid` and `setuid`, in this order, because permission to change groups
   is lost with the change of the user.

Details:

- Nothing is changed if real and effective ids already match the requested ones.
- Supplementary groups of the caller are never kept after a change. If the user is not
  known, or only the gid is requested, then the target gid is the only group.
- `setUID` alone does not change the gid.
- Hooks from the config provided by the caller run before the change of the user.
- `execv` applies the change to the current process.

## Information about a process (Linux and macOS)

`getProcessInfo` returns null whenever the process cannot be inspected, so that a caller
that checks the owner before sending a signal refuses in this case.

- On Linux, UID is read from `/proc/<pid>/status`, and not from the owner of the directory,
  which is root for processes that are not dumpable. The time of start comes from
  `/proc/<pid>/stat` and the boot time in `/proc/stat`. `stat` is read twice to notice that
  the PID was reused in between.
- On macOS, `proc_pidinfo` is used. druntime has no bindings for it, so they are declared
  in the module.

## Utilities

`utils.d` provides `resolveProgram` (lookup in `PATH`), `isProcessRunning` (Posix and
Windows implementations), and the Posix-only helpers for system users: `SystemUser`,
`getSystemUser`, `getCurrentUser`, `isCurrentUser` and `systemUserExists`.
