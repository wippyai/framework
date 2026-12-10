<p align="center">
    <a href="https://wippy.ai" target="_blank">
        <picture>
            <source media="(prefers-color-scheme: dark)" srcset="https://github.com/wippyai/.github/blob/main/logo/wippy-text-dark.svg?raw=true">
            <img width="30%" align="center" src="https://github.com/wippyai/.github/blob/main/logo/wippy-text-light.svg?raw=true" alt="Wippy logo">
        </picture>
    </a>
</p>
<h1 align="center">LLM Module</h1>
<div align="center">

Unified interface for Large Language Models in Wippy Framework

![Latest Release](https://img.shields.io/github/v/release/wippyai/framework?style=flat-square)
[![Documentation](https://img.shields.io/badge/Wippy-Documentation-brightgreen.svg?style=flat-square)][wippy-documentation]


</div>


## Overview

The LLM module provides a single, consistent way to work with Large Language Models from multiple providers. Instead of learning different APIs for OpenAI, Anthropic, Google, and others, you use one interface that works across all of them.

It supports text generation, tool calling, structured output, embeddings, and streaming. Models can be referenced by name or by class (like "fast" or "reasoning"), and the system automatically picks the best available option. Usage tracking and cost calculation are automatic.

## Thinking display

Set `thinking_display` in call options or model route options to `summarized`,
`omitted`, or `updates`. Leave it unset to keep the provider default.

Claude and Bedrock Claude send `thinking.display` only with enabled or adaptive
thinking. `updates` also adds the provider's required beta, keeping existing
beta names. OpenAI Responses requests `reasoning.summary = "auto"` for
`summarized`, and omits the summary field for `omitted`. Gemini uses
`generationConfig.thinkingConfig.includeThoughts` with `true` or `false` only
when the route declares `thinking = "adaptive"`. Its default remains `none`.
OpenAI and Gemini map `updates` to `summarized` with one warning per request.
Generic OpenAI-compatible endpoints ignore any display value with one warning
per request. Unknown values are ignored with one warning per request.

Successful responses always include `metadata.thinking` and
`metadata.thinking_kind`. Without readable output, they contain `""` and `none`,
or `""` and `withheld` when the provider supplies opaque reasoning evidence.
An empty string alone does not mean the provider withheld reasoning.

With readable output, Claude and Bedrock use `progress` for requested `updates`
and `summary` otherwise. Gemini thoughts and OpenAI reasoning summaries use
`summary`. OpenAI reasoning text and compatible plain reasoning use `text`.
Compatible detail summaries use `summary`; readable detail text takes
precedence over a mirrored plain reasoning field. Other readable kinds fall
back to `text`. The requested display mode labels output only after readable
text exists; a request never creates captured thinking.

Readable text takes precedence over opaque blocks. Signed blocks and replay
metadata remain unchanged. Gemini thought parts never enter the answer.
Thinking stream chunks retain `{type = "thinking", content = "..."}` and can
include optional `kind = "summary"`, `"text"`, or `"progress"`, without Session
markers. Empty chunks do not establish readable capture.

## Providers

- **OpenAI** - GPT-4o, GPT-4o-mini, O1 reasoning models, embeddings
- **Anthropic** - Claude 3.7 Sonnet (with extended thinking), Claude 3.5 Sonnet/Haiku
- **Google** - Gemini 2.0 Flash via Vertex AI, Gemini Pro via Generative AI API
- **Local models** - LM Studio, Ollama, or any OpenAI-compatible endpoint

## Features

**Smart model resolution** - Reference models by exact name (`gpt-4o`), class (`fast`), or explicit class syntax (`class:reasoning`). Generation, structured output, and evaluation can move to the next model in the requested class by priority when a model cannot serve the call, before streaming output starts. Existing class membership and provider configuration are sufficient.

**Tool calling** - Models can call external functions. Define tools with JSON schemas, and the module handles the conversation flow.

**Structured output** - Get validated JSON responses matching your schema.

**Prompt caching** - For Claude models, mark parts of prompts for caching to reduce costs and latency on repeated calls.

**Usage tracking** - Automatic token and cost tracking per request with user attribution.

**Streaming** - Real-time response streaming via Wippy's process communication system.

**Discovery** - Query available models, capabilities, pricing, and provider status.

## Documentation

See **[src/docs/llm.spec.md](src/docs/llm.spec.md)** for complete API documentation, examples, and usage patterns.

## License

See [LICENSE](LICENSE) for details.

---

[wippy-documentation]: https://docs.wippy.ai
[wippy-framework]: https://github.com/wippyai/framework

Message metadata can set `preserve_position = true` to retain a system or
developer message at its conversation position. Prompt consolidation keeps it
separate from adjacent messages of the same role, and no driver moves it into
the top-level system prompt or instructions. See the Positional Notes section of
[src/README.md](src/README.md).
