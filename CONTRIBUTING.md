# Contributing to the Wippy framework

Thanks for helping. This guide covers the short path from an issue to a merged
pull request. If you work through an AI coding agent, point it at
[AGENTS.md](AGENTS.md); it has the exact commands and conventions.
[DEVELOPMENT.md](DEVELOPMENT.md) explains how modules, entries and tests work.

## Pick something to work on

- Issues labeled [`good first issue`](https://github.com/wippyai/framework/labels/good%20first%20issue)
  are small and self-contained.
- Issues labeled [`agent-ready`](https://github.com/wippyai/framework/labels/agent-ready)
  name the files to read, the change to make and the command that must pass.
  They are written so a coding agent can finish them with a person reviewing.
- For anything larger, open an issue or start a
  [discussion](https://github.com/orgs/wippyai/discussions) first so we can
  agree on the approach before you write code.

Comment on the issue to say you are taking it.

## Set up

Install the [Wippy CLI](https://wippy.ai/en/start/installation/) (latest
release), `jq`, and Python 3.10 or newer. No Hub account is needed.

```sh
git clone https://github.com/<you>/framework.git
cd framework
make install
```

## Test

```sh
make run-lint
make run-tests
```

While you work on one module, run only its suite, for example
`make -C src/llm/test lint test`.

## Pull requests

1. Branch from `master` and keep the change to one module where you can.
2. Add or update tests for changed behavior.
3. Use a [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/)
   title scoped by module, such as `fix(relay): keep routing after invalid input`.
   Release Please uses it to version the module.
4. Do not edit `CHANGELOG.md` or `.release-please-manifest.json`.
5. Fill in the pull request template, including the commands you ran.
6. CI must pass. A maintainer reviews and merges.

Contributions are accepted under the [MPL-2.0](LICENSE) and the
[Developer Certificate of Origin 1.1](https://github.com/wippyai/.github/blob/main/DCO.md). There is no CLA. Sign off
every commit with `git commit -s`, which adds a `Signed-off-by` trailer with
your name and email; the DCO check fails a pull request with an unsigned commit.
To sign off commits already on your branch, run `git rebase --signoff master`.

## Response times

[PENDING JD/JOHN] Maintainers aim to reply to issues within 24 hours and review
PRs within 48 hours.

## Security

Do not report vulnerabilities in public issues. See [SECURITY.md](SECURITY.md).

## Conduct

This project follows the
[Wippy code of conduct](https://github.com/wippyai/.github/blob/main/.github/CODE_OF_CONDUCT.md).
