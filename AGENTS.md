# Agent instructions

Instructions for AI coding agents (Claude Code, Codex and others) working in
this repository. People should start with [CONTRIBUTING.md](CONTRIBUTING.md).

This repository holds the Wippy framework: Lua modules (`wippy/actor`,
`wippy/agent`, `wippy/llm`, `wippy/relay` and others) that are published
separately to the Wippy Hub. [DEVELOPMENT.md](DEVELOPMENT.md) explains entry
kinds, requirements, the type system, the test API and publishing. Read it
before changing a module, with one correction: run tests with `wippy test`.
`wippy run test` now fails with "run it with 'wippy test'".

## Toolchain

- The Wippy CLI, latest release (CI installs the newest
  `wippyai/runtime` release). Install it from https://hub.wippy.ai/install.sh
  or build it from the runtime repository.
- `jq` and Bash, for `scripts/run-wippy.sh` (`make test-runtime`).
- Python 3.10 or newer, for `make check-manifests`.
- Go 1.26 or newer, only for `make test-runner-go`.

No Hub account or token is needed to install dependencies or run tests.

## Commands

Run these from the repository root unless a directory is shown.

| Task | Command |
| --- | --- |
| Install test dependencies for every module | `make install` |
| Lint every module | `make run-lint` |
| Test every module | `make run-tests` |
| Lint one module | `make -C src/relay/test lint` |
| Test one module | `make -C src/relay/test test` |
| Runtime contract tests | `make test-runtime` |
| Manifest and release-config checks | `make check-manifests` |
| Script unit tests | `python3 -B -m unittest discover -s scripts -p '*_test.py'` |
| Test-runner Go harness | `make test-runner-go` |

Run `wippy install` in `src/<module>/test` before the first lint or test of
that module. `make run-tests` and `make run-lint` cover the modules listed in
`TEST_MODULES` in the `Makefile`.

To run one test entry, pass a substring of its name to `wippy test`, with the
same `-o` overrides the module's `test/Makefile` uses:

```sh
cd src/relay/test
wippy test -o wippy.relay:application_host:default=app:processes \
  -o wippy.relay:user_security_scope:default=app:user consts
```

PostgreSQL variants (`make -C src/migration/test test-postgres`,
`make -C src/usage/test test-postgres`) need the database that CI starts; see
the `migration-postgres` job in `.github/workflows/ci.yml`.

## Layout

| Path | Contents |
| --- | --- |
| `src/<module>/` | One published module. Flat modules keep sources here; others use `src/<module>/src/` |
| `src/<module>/test/` | A separate test application with its own `wippy.yaml`, `wippy.lock` and `Makefile` |
| `src/<module>/CHANGELOG.md` | Written by Release Please |
| `test-harness/` | Test-runner regression apps and the Go harness |
| `scripts/` | Release, manifest and runtime test helpers |
| `.github/actions/setup-wippy/` | Installs and verifies the latest runtime release in CI |

## Conventions

- Lua uses inline Luau-style type annotations. LuaDoc comments are ignored by
  the linter. `wippy lint --level error` must be clean.
- Every test entry has `meta.type: test`.
- Module manifests (`wippy.yaml`) carry no `version`; Release Please owns it.

## Do not change unless a maintainer asks

- `CHANGELOG.md` files, `.release-please-manifest.json` and
  `release-please-config.json`.
- `.github/workflows/release.yml`, `publish-companion.yml` and
  `.github/actions/setup-wippy/` (release signing key and verification).
- Hashes in `wippy.lock` files. `wippy install` can rewrite a test lock (for
  example `src/session-util/test/wippy.lock`); revert that unless the change
  needs it.

Runs leave empty `wippy.lock.runtime.lock` files next to each `wippy.lock`.
They are not ignored by Git. Delete them or leave them unstaged; stage files by
name rather than with `git add -A`.

## Commits and pull requests

- Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/)
  scoped by module, for example `fix(llm): stream tool call arguments as JSON text`.
  Release Please reads these to version each module, so the scope matters.
- A commit belongs to every module whose files it touches. Keep changes to one
  module per PR where you can.
- PRs are usually squash-merged, so the PR title becomes the commit message.
- Put the commands you ran and their results in the PR description.

## License and DCO

Every module in `src/` is licensed under the
[Mozilla Public License 2.0](LICENSE).
Contributions are accepted under the same license and the
[Developer Certificate of Origin 1.1](https://github.com/wippyai/.github/blob/main/DCO.md). There is no CLA.

- Every commit needs a `Signed-off-by` trailer (`git commit -s`) from the
  person who certifies the DCO. The DCO check fails the pull request otherwise.
- An agent must not add a `Signed-off-by` for a person. Leave the sign-off to
  the person who reviewed the change and is submitting it.
