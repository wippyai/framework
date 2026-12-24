# perf/test-runner-parallel

Branch: `perf/test-runner-parallel`, from `master` at `fc51611`. `src/test` on
`master` is equal to the tag `test-v0.4.25`.
Old branch for comparison: `perf/test-parallel` (`78b890b`, base
`test-v0.4.25`).
Application: FindMeApartment (`tg-apartments-bot`, commit `803ba8f7`),
`wippy test --config .wippy.test.yaml`, 1854 tests in 113 suites.

## Problem

`src/test/runner.lua` starts one test entry at a time and waits for its
result. Each entry runs in its own process, so a large application uses one
CPU core, and most of the run is a wait for one entry process.

## Old solution and its faults

`78b890b` always runs `system.runtime.cpu_count()` suites at the same time.

- There is no switch. Suites that share a database or other state run
  together without a way to go back to one entry at a time.
- The runner needs the `system` module. The Go harness of the framework
  (`make test-runner-go`, also in CI) has no `system` module, so with the old
  runner all its coordination, deadline and teardown tests fail.
- The late event check became `verdict.is_event_applicable(ref_id, ref_id,
  status)`. It compares the entry with itself, so only the status check
  remains.
- No test covers the parallel scheduling.
- The README does not tell about the parallel run. It still says that an
  expired suite tears down "before starting another entry or suite".
- With 18 suites at the same time the run needs about 140 MB more memory.

## New solution

One commit, `c9bbadc` perf(test): run suites in parallel when
`WIPPY_TEST_WORKERS` is set.

- The new `env.variable` `wippy.test:workers` reads `WIPPY_TEST_WORKERS`.
  Without it the runner runs one entry at a time, inline, as before. An
  invalid value (zero, a word, a fraction) stops the run with an error before
  any entry starts.
- With N greater than one, up to N suites run at the same time in coroutines.
  The entries of one suite still run one after another, with the same entry
  and suite timeouts.
- Each suite keeps its output and its failures. The runner prints them in
  suite order, so the report does not depend on the suite that finishes
  first.
- A case event is attributed to its suite and is accepted only from the entry
  that runs in that suite now.
- A worker that fails stops the scheduling of new suites. The runner waits
  for the other workers, then reports the error.
- The scheduling state is in a table. The go-lua version of the harness
  (v1.6.2) loses a write to a local of the enclosing function after a failed
  `pcall`. go-lua v1.8.2 of the runtime does not have this fault.
- README: a new section "Parallel suites".

Tests: `test-harness/go/runner_parallel_test.go` with a cooperative scheduler
mock (`testdata/parallel_env.lua`):

| Scenario | On `master` | On the old branch | New |
|---|---|---|---|
| `sequential`: one entry at a time without the variable | pass | fail (`system` missing) | pass |
| `parallel`: suite `a` waits for suite `b`, at most 2 entries run, no overlap inside a suite, output and failures in suite order | fail (deadlock) | fail | pass |
| `invalid_zero`, `invalid_word`, `invalid_fraction` | fail (no error) | fail | pass |
| `worker_error`: conflicting `suite_timeout` stops the run | pass | fail | pass |

## Results

Machine: 18 cores, macOS. Other jobs kept the load average between 180 and
740, so wall time has a large spread. Mean ± standard deviation of 5 runs,
interleaved, `GOGC=400`. All runs pass 1854 tests.

Application, stdout through a pipe, runtime `main` (`1776eba75`):

| Runner | Wall, s | CPU, s | Max RSS, MB | Instructions, G |
|---|---|---|---|---|
| `test-v0.4.25` | 25.86 ± 6.49 | 4.27 ± 0.43 | 671 ± 24 | 42.75 ± 0.40 |
| new, variable not set | 22.12 ± 9.37 | 4.28 ± 0.65 | 648 ± 39 | 43.06 ± 1.16 |
| new, `WIPPY_TEST_WORKERS=18` | 15.62 ± 7.04 | 4.40 ± 0.84 | 740 ± 59 | 43.38 ± 0.79 |
| old branch | 15.67 ± 9.11 (4 runs) | 4.71 ± 0.62 | 809 ± 22 | 43.85 ± 0.57 |

Application, runtime branch `perf/boot-fast-path` (the `io.flush` fix removes
the disk sync of each output line):

| Runner | Mode | Wall, s | CPU, s | Max RSS, MB |
|---|---|---|---|---|
| `test-v0.4.25` | file | 11.84 ± 4.58 | 3.19 ± 0.25 | 601 ± 39 |
| `test-v0.4.25` | pipe | 15.28 ± 1.98 | 3.63 ± 0.37 | 584 ± 24 |
| new, `WIPPY_TEST_WORKERS=4` | file | 7.11 ± 5.09 | 3.41 ± 0.16 | 728 ± 30 |
| new, `WIPPY_TEST_WORKERS=4` | pipe | 7.21 ± 2.67 | 3.75 ± 0.34 | 643 ± 62 |
| new, `WIPPY_TEST_WORKERS=18` | file | 4.08 ± 1.08 | 3.40 ± 0.35 | 696 ± 73 |
| new, `WIPPY_TEST_WORKERS=18` | pipe | 7.78 ± 1.75 (4 runs) | 4.00 ± 0.68 | 739 ± 53 |

At a lower load (about 75) one earlier run showed the runner time: 11.2 s
with one entry at a time and 2.3 s with 18 workers.

The CPU time does not change. The wall time goes down because the runner
waits for several entry processes at the same time. Each running suite keeps
its own process and Lua state, so the memory grows with the worker count.

Framework tests with the installed `wippy`, runner time from the report, 7
runs:

| Tests | `master` | new, 1 worker | new, 4 workers |
|---|---|---|---|
| `src/test` (39 tests) | 0.43 ± 0.11 s | 0.58 ± 0.28 s | 0.46 ± 0.12 s |
| `test-harness/runner-timeout` | 0.99 ± 0.05 s | 0.99 ± 0.05 s | 0.77 ± 0.02 s |

The two timeout suites of `runner-timeout` run at the same time with 4
workers. The CPU time is 0.31 s in all cases.

## Checks

- `make test-runner-go` (`go test -race`, `go vet`) passes.
- `wippy lint --level error` is clean for `src/test` and the four runner
  harnesses.
- `src/test`: 39 tests pass, 1 skipped.
- `test-harness/runner` passes with `WIPPY_FRAMEWORK_ROOT` set. Without it 4
  tests fail on `master` too.
- `runner-results`, `runner-hook-failure`, `runner-timeout`: the verify
  scripts pass, also with `WIPPY_TEST_WORKERS=2`.
- The application run passes with 1 and with 18 workers. The sorted output
  lines are equal. Only the case order of `newbuilds korter match` differs,
  and it also differs between two runs with one worker.

## Not checked

- Linux.
- Wall time at a low machine load.
- Suites of other applications that share a database. The variable is off by
  default for this reason.
- A race of the runtime can fail all entries with "host is not running"
  (the test host can start after the runner). It does not depend on the
  runner. See `docs/perf/boot-fast-path.md` in the runtime branch
  `perf/boot-fast-path`.

## Recommendation

`tools/test-gate.sh` of the application can set `WIPPY_TEST_WORKERS` when its
suites do not share state.
