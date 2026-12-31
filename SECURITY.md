# Security policy

## Report a vulnerability

Do not open a public issue, discussion or pull request for a security problem.

Report it privately on GitHub: open this repository's **Security** tab and
choose **Report a vulnerability**. If you cannot use GitHub, email
[team@spiralscout.com](mailto:team@spiralscout.com).

Include:

- the affected module and version (for example `wippy/llm` 0.5.30) and the
  Wippy runtime version (`wippy version`)
- what an attacker can do and what access they need
- steps, entries or Lua code that reproduce it
- logs, with tokens, keys and personal data removed

## Supported versions

Each module in `src/` is released on its own (tags such as `llm-v0.5.30`).

| Version | Security fixes |
| --- | --- |
| Latest release of each module | Yes |
| Older releases | No |

Fixes ship as a new release of the affected module. Check that the problem
still exists in the latest release before you report it.

## What to expect

- We acknowledge the report within [PENDING JD/JOHN: number of business days].
- We confirm the problem, work on a fix, and agree a disclosure date with you.
- We publish a GitHub security advisory for this repository when the fix is
  released, and credit you unless you ask us not to.

Please keep the details private until the advisory is published.
