## What changed

<!-- What this PR does and why. Link the issue: Closes #123 -->

## Module(s)

<!-- For example: llm, agent -->

## How it was tested

<!-- List the commands you ran and their results, for example
`make -C src/llm/test lint test`. Name any check you could not run and why. -->

## Checklist

- [ ] The PR title follows Conventional Commits and is scoped by module, for example `fix(llm): ...`
- [ ] Tests cover the changed behavior, and `wippy lint --level error` is clean for each changed module
- [ ] I did not edit `CHANGELOG.md`, `.release-please-manifest.json` or module versions
- [ ] No stray `wippy.lock` or `wippy.lock.runtime.lock` changes are included
- [ ] I reviewed every line of this change, including code written by an AI agent
- [ ] Every commit is signed off (`git commit -s`) under the [DCO 1.1](https://github.com/wippyai/.github/blob/main/DCO.md), and I license this contribution under MPL-2.0
