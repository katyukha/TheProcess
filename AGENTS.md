# AGENTS.md

This file gives coding agents and human contributors guidance for this
repository. How the library works inside is described in
[`ARCHITECTURE.md`](ARCHITECTURE.md), user-facing API and examples are in
[`README.md`](README.md).

## Project overview

`theprocess` is a D library (DUB package) that wraps `std.process` with a
builder-style API for configuring and running external processes. It supports
`execute`, `spawn`, `pipe`, and (Posix-only) `execv`, plus running a process as
a different user on Posix. The optional `theprocess:vibe` subpackage integrates
`execute` with vibe.d.

## Commands

```sh
dub build                  # build the static library into ./build/
dub test                   # run all tests of the main package
dub test -b unittest-cov   # the same with coverage (what CI runs)
dub test :vibe             # run tests of the theprocess:vibe subpackage (Posix only)
```

There is no linter or formatter configured.

## Tests

- Tests are inline `unittest` blocks run by the default druntime runner, so there
  is no way to run a single test. The whole suite takes a few seconds.
- Only `unit-threaded:assertions` is used (`.should ==`, `.shouldBeTrue`,
  `.shouldThrow!E`), not the unit-threaded runner.
- Tests that really switch the user are skipped without root. After changes there,
  build the tests and run `build/theprocess-test-unittest` as root, for example in a
  container. CI does it on Linux.

## Portability

CI (`.github/workflows/tests.yml`) builds and tests on Linux, Windows and macOS.
The oldest supported compilers are `dmd-2.112.0` and `ldc-1.42.0`.

- Anything that touches uid/gid, passwd, `execv` or wait strategies must be under
  `version(Posix)`, including its re-export in `source/theprocess/package.d` and its
  tests.
- Tests that run a real program need a Windows branch (see the `.sh` / `.cmd` script
  pairs in the tests of `process.d`) or a `version(Posix)` guard.

## Rules for changes

- A new public symbol must be re-exported in `source/theprocess/package.d`.
- A new configuration option of `Process` needs:
  - both a mutating `set*` / `add*` method that returns `void`, and a `const`
    `with*` / `in*` method that returns a new `Process`;
  - its field copied in `Process.copy()`, otherwise every `with*` / `in*` call
    silently drops it;
  - support in `execv`, which does not share code with `execute`, `spawn` and `pipe`.
- Code that renders args, environment or output into a message must replace masked
  values. Building the message on `Process.toString` is enough for args and
  environment.
- Captured output must be the same in both implementations of `execute`.
- `UserSwitch.apply` runs between `fork` and `exec`: do not allocate, take locks or
  look up names there.
- The main package must not depend on `vibe-core`.

## Documentation and releases

- Keep `README.md`, `CHANGELOG.md`, `ARCHITECTURE.md`, this file and doc comments
  consistent with the code, and update them in the same change.
- User-visible changes get an entry in `CHANGELOG.md` under the upcoming release.
  Breaking changes are called out in a `### Breaking` section.
- The package version comes from git tags (`vX.Y.Z`), `dub.sdl` has no version field.
- `docs/`, `docs.json`, `build/` and `dub.selections.json` are ignored build outputs.

`CLAUDE.md` and `ROADMAP.md` are local notes ignored by git. Do not commit them, and
do not refer to them for information from tracked files.
