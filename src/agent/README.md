<p align="center">
    <a href="https://wippy.ai" target="_blank">
        <picture>
            <source media="(prefers-color-scheme: dark)" srcset="https://github.com/wippyai/.github/blob/main/logo/wippy-text-dark.svg?raw=true">
            <img width="30%" align="center" src="https://github.com/wippyai/.github/blob/main/logo/wippy-text-light.svg?raw=true" alt="Wippy logo">
        </picture>
    </a>
</p>
<h1 align="center">Agent Module</h1>
<div align="center">

[![Documentation](https://img.shields.io/badge/Wippy-Documentation-brightgreen.svg?style=flat-square)][wippy-documentation]

</div>

See [Attention tools](ATTENTION.md) for interface inspection, compact result history and trait read limits.

## Thinking display

Set `thinking_display` on an agent registry entry's `data` to `summarized`,
`omitted`, or `updates`. Discovery and compilation preserve the value, and the
runner passes it to LLM call options alongside `thinking_effort`. A string in
`agent_options.thinking_display` overrides the registry value. An unset value
inherits model route options.

The provider controls which reasoning it returns. OpenAI and Gemini use
`summarized` for `updates` and log one warning. Generic OpenAI-compatible
endpoints ignore display requests with one warning. The LLM response carries
readable text in `metadata.thinking` and its kind in `metadata.thinking_kind`.

[wippy-documentation]: https://docs.wippy.ai
[wippy-framework]: https://github.com/wippyai/framework
