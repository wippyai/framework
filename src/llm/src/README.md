# LLM

Multi-provider LLM integration library with contract-based architecture, smart model resolution, and streaming.

## Installation

```yaml
- name: dep.wippy.llm
  kind: ns.dependency
  component: wippy/llm
  version: ">=v0.4.0"
```

## Text Generation

```lua
local llm = require("llm")

-- Smart model resolution: name -> class -> class:prefix
local result, err = llm.generate("Hello!", {model = "claude-sonnet"})
local result, err = llm.generate("Hello!", {model = "claude"})
local result, err = llm.generate("Hello!", {model = "class:fast"})

-- Direct provider call (skip model discovery)
local result, err = llm.generate("Hello!", {
    model = "claude-sonnet-4-20250514",
    provider_id = "wippy.llm.claude:provider"
})
```

### Generation Options

```lua
local result = llm.generate(builder, {
    model = "claude",
    temperature = 0.7,
    max_tokens = 1000,
    thinking_effort = 50,   -- 0-100, for thinking-capable models
    top_p = 0.9,
    frequency_penalty = 0.5,
    presence_penalty = 0.5,
    stop_sequences = {"END"},
    seed = 12345,
    cache_ttl = "1h",       -- prompt cache lifetime: "5m" (default) or "1h"
    guardrail = { identifier = "gr7wblcxdk6sht", version = "1" },  -- see Bedrock guardrails
    stream = {
        reply_to = process.self(),
        topic = "llm_stream",
        buffer_size = 10
    }
})
```

### Route facts

Each provider route declares what the model accepts on the wire. These optional facts use a fixed vocabulary:

| Fact | Values | Meaning |
|---|---|---|
| `thinking` | `adaptive`, `budget`, `none`, `always` | How thinking effort is encoded |
| `sampling` | `true`, `false` | Whether temperature, top_p and top_k are accepted |
| `forced_tool_choice` | `true`, `false` | Whether `tool_choice = "any"` or a named tool is accepted |
| `structured_output` | `native`, `tool` | Native JSON schema output or a structured-output tool |
| `deferred_tools` | `true`, `false` | Whether tools can be declared deferred and offered later by reference from a tool result |

Missing facts preserve each driver's defaults. Claude and Bedrock default to budget thinking, sampling and forced tool choice enabled, and tool-based structured output. OpenAI, OpenAI-compatible and Google default to no thinking. Invalid fact values (outside the fixed vocabulary above) produce an `invalid_request` error naming the route, key and allowed values. A value inside that vocabulary but outside what a specific driver can honor is also `invalid_request`, naming the fact, the value and that driver's supported values: Bedrock only supports tool-based structured output, OpenAI and OpenAI-compatible only support `adaptive` or `none` thinking, and Google only supports `none` thinking.

Facts are normalized when building generation and structured-output requests. Discovery cards, `llm.available_models`, `llm.resolve_model`, and resolver results retain their original shape. Canonical route facts win over legacy forms and caller options. Resolved calls ignore caller `model_profile` and reject caller `accepts`. Direct calls can declare facts:

```lua
local response, err = llm.generate("Explain the result", {
    provider_id = "wippy.llm.claude:provider",
    model = "claude-sonnet-5",
    accepts = { thinking = "adaptive", sampling = false },
    thinking_effort = 50,
    temperature = 0.7
})
-- response.metadata.adjusted.temperature = { requested = 0.7 }
```

When `sampling = false`, the request removes temperature, top_p and top_k. When `thinking = "none"`, it removes a positive thinking_effort. Each removal appears in `metadata.adjusted[param] = { requested = value, sent = nil }` (Lua omits the nil field). With caller `strict = true`, adjustments fail with `invalid_request` naming the parameters before the provider HTTP request. The strict flag and fact/legacy options are not sent as driver request options.

Claude and Bedrock thinking never injects a temperature; the provider default is already 1. A request that thinks, in budget, adaptive or always mode, sends a caller temperature of 1 unchanged with no adjustment. Any other caller temperature is dropped, never sent, and reported as `metadata.adjusted.temperature = { requested = value }` (no `sent`). The same applies to a top_p outside 0.95 to 1 (in always mode, other than 0.99) and, on Bedrock, to any top_k. With `sampling = false`, each option is reported once, since sampling removal already stripped it before the driver saw it.

Adaptive Claude and Bedrock requests with positive thinking_effort send `thinking.type = "adaptive"` and an effort level in `output_config`; they do not calculate a budget. An absent or zero effort sends no thinking fields.

Adaptive OpenAI-compatible requests map a positive thinking_effort to `reasoning_effort`: `low` below 25, `medium` below 75, `high` otherwise. An absent or zero effort sends no `reasoning_effort`, because many OpenAI-compatible servers (vLLM chat templates such as Gemma and Qwen) turn thinking on for any `reasoning_effort` they receive.

`always` is for models whose thinking cannot be turned off, where omitting `thinking` and sending `{ type = "adaptive" }` are equivalent: Claude Opus 5.5, Sonnet 5.5, Haiku 5.5, Opus 5, Sonnet 5 and the Fable 5.x models. Claude and Bedrock send the adaptive thinking object on every request. A positive thinking_effort adds its effort level in `output_config`, exactly as `adaptive`; an absent or zero effort sends no `output_config`, so the model's default effort applies. Use `adaptive` only for models where an omitted thinking object means no thinking (Claude Opus 4.6, 4.7, 4.8 and Sonnet 4.6), and never declare `none` for a model that thinks when `thinking` is omitted. OpenAI, OpenAI-compatible and Google reject `always`. Routes for 5.x models that declare `adaptive` keep sending no thinking object at zero effort until they are changed to `always`.

The forced tool choice rule is provider-agnostic: a route with `forced_tool_choice = false` rejects a `tool_choice` of `"any"` or a tool name, for every driver, unless the caller permits `tool_choice_fallback = "auto"`. The caller must enforce tool use itself when accepting that fallback. The response reports `metadata.tool_choice = { requested = "any", sent = "auto" }` independently of `metadata.adjusted`. A route that can only produce structured output by forcing a tool (`structured_output = "tool"`, Bedrock's only mode) rejects `forced_tool_choice = false` the same way. Native Claude structured output requires `additionalProperties: false` on every object in the schema; an open object is rejected with its path.

Legacy forms remain supported through the normalizer:

| Legacy form | Canonical form / behavior |
|---|---|
| Route `options.reasoning_model_request = true` | Only on a route whose driver declares it owns this flag (OpenAI, OpenAI-compatible): `thinking: adaptive`, `sampling: false`; false, absent, or a driver that does not declare it derives nothing |
| Route `options.model_profile.thinking_mode = adaptive_only` | `thinking: adaptive` only (not `always`) |
| Route `options.model_profile.forced_tool_choice` | `forced_tool_choice`, preserving both true and false |
| Route `options.model_profile.structured_output_mode = native` | `structured_output: native` |
| Caller `reasoning_model_request = true` | Same driver-declares-it rule as the route form; when it applies, derives adaptive thinking and no sampling unless canonically declared on the route |
| Direct caller `model_profile` | Same legacy mappings; direct caller `accepts` wins |
| Connection keys in route `options` | Still supported; use route `context` for new configuration |

`reasoning_model_request` is a legacy flag owned by the driver that historically read it: a driver's `contract.binding` entry declares `meta.legacy_reasoning_flag: true` (OpenAI, OpenAI-compatible) to opt in. A route or provider entry bound to any other driver (Claude, Bedrock, Google, or a custom driver that never declared it) ignores the flag entirely; the request behaves exactly as if it were absent.

Provider open context composition is unchanged: provider entry `driver.options`, then route `context`, then route `options`. Request defaults come from route `options`, with caller options on top. Timeout and retry retain their existing transport handling. Embed and evaluate paths do not normalize route facts.

### Request passthrough

`options.request` carries provider wire fields the contract options do not model. The driver maps every contract option first, then deep-merges `request` into the wire body: `request` values win on conflict, maps merge recursively, and arrays and scalars replace. The merge never writes into the caller's or the route's tables.

Keys a driver builds structurally cannot be set this way; a `request` naming one fails with `invalid_request` naming the key, before the provider HTTP request:

| Driver | Reserved keys | Also reserved for structured output |
|---|---|---|
| Claude | `model`, `messages`, `system`, `tools`, `tool_choice`, `stream` | `output_config.format` |
| Bedrock (Converse) | `messages`, `system`, `toolConfig` | |
| OpenAI (Responses) | `model`, `input`, `instructions`, `tools`, `tool_choice`, `stream` | `text.format` |
| OpenAI-compatible | `model`, `messages`, `tools`, `tool_choice`, `stream`, `stream_options`, `usage` | `response_format` |
| Google | `contents`, `systemInstruction`, `tools`, `toolConfig` | `generationConfig.responseSchema`, `generationConfig.responseJsonSchema`, `generationConfig.response_mime_type`, in either casing |

A dotted entry reserves that nested field and every parent of it: a structured-output request may still set `text.verbosity` or `output_config.effort`, but not replace `text` or `output_config` with a value that is not an object. Generate leaves the structured-output fields open.

The output a request sends is decided once per route, before the card's `output_tokens` cap and context admission. Budget thinking (declared, or the Claude and Bedrock default at a positive effort) needs `max_tokens` above its budget, so a smaller or unset value rises to budget + 1024. The card cap then applies to the result and the budget shrinks to fit, keeping 1024 tokens for the answer where the 1024 minimum budget allows; a cap of 1024 or less sends no thinking. A changed caller value is reported as `metadata.adjusted.max_tokens = { requested, sent }` where `sent` is the wire value, a shrunk budget as `metadata.adjusted.thinking_budget`, and dropped thinking as `metadata.adjusted.thinking_effort`; `strict` rejects all three. Admission reserves that output, including the 2000 tokens Claude and Bedrock send for an unset `max_tokens`. A driver declares those two facts in its binding's `meta.output_policy` (`thinking`, `default_max_tokens`); without one, only the card cap on a caller value applies.

`request` is raw wire data: route facts, the card's `output_tokens` cap and `metadata.adjusted` describe the contract options, not the request. A route that declares `sampling: false` and sends `request.temperature` sends that temperature. Maps merge into the mapped body rather than replacing it, so a `request.thinking` on a budget route keeps the mapped `budget_tokens`; declare the matching route facts instead of overriding them through `request`. `request` applies to `generate` and `structured_output`; `embed`, `evaluate` and `status` do not send it.

`request` belongs to the route: route `options.request` from the catalog always applies, while a caller `request` on a resolved call is rejected with `invalid_request`, like caller `accepts`. Direct `provider_id` calls may pass `request`:

```lua
local response, err = llm.generate("Hello", {
    provider_id = "wippy.llm.claude:provider",
    model = "claude-sonnet-5-5",
    request = { thinking = { type = "between_tools" } }
})
```

### Bedrock guardrails

`guardrail` applies an Amazon Bedrock guardrail to the end user's own words. Mark the user message
that holds them with `metadata.guard_content = true`: the guardrail then assesses the text of
marked messages and the model's reply, not the system prompt, the other messages, tool results or
images.

```lua
local builder = prompt.new()
    :add_system("You are a shopping assistant.")
    :add_user("Which plan fits two lines?")
    :add_assistant("Here are three plans.")
    :add_user(user_input, { guard_content = true })

local result = llm.generate(builder, {
    model = "claude-bedrock",
    guardrail = {
        identifier = "gr7wblcxdk6sht",    -- guardrail ID or ARN
        version = "1",                    -- published version, or "DRAFT"
        trace = "enabled",                -- optional: enabled, disabled, enabled_full
        stream_processing_mode = "async"  -- optional, streamed calls: sync, async
    }
})
```

The Bedrock driver sends each text part of a marked message as a `guardContent` block and the
guardrail as `guardrailConfig`, with `streamProcessingMode` on ConverseStream only. Once a request
carries `guardContent`, Bedrock assesses only those blocks of the input; AWS notes that a word
filter can still match other content. The guardrail goes only with guarded text: a request with
none (no marked message, or a marked message holding only images or blank text) carries no
guardrail, since Bedrock would then assess every message. The prompt builder keeps a marked
message whole, apart from the messages around it. Only user messages carry the marker; a marker on
any other message fails the call with `invalid_request`.

A route can set `guardrail` in its `options`, so that every call of the route carrying a marked
message is guarded; a call's `guardrail` replaces the route's. `identifier` and `version` are
strings (quote a numeric version in YAML). Other keys and other values fail with
`invalid_request` before the provider request.

A driver binding that applies the option declares `meta.guardrail: true`; the Bedrock driver does.
A call whose route has another driver fails with `invalid_request` before the provider request,
and such a route in a fallback chain is skipped, so a guarded call is answered with its guardrail
or fails.

An intervention is a response with `finish_reason = "filtered"` and the guardrail's message as
`result`, streamed as content. Bedrock reports masking by a sensitive information filter
(`ANONYMIZE`) the same way, with the masked answer as `result`; the trace tells the two apart.
Structured output that a guardrail stops fails with `content_filtered` and the guardrail's message.
With `trace` enabled, `metadata.guardrail_trace` holds Bedrock's guardrail assessment, which
contains the unmasked values: treat it as sensitive.

Configure either `options.guardrail` or `options.request.guardrailConfig` per request. Combining them returns `invalid_request`.

To have a guardrail evaluate the whole request instead, set `guardrailConfig` through
`options.request`.

### OpenAI-compatible reasoning

The OpenAI-compatible driver returns a response's reasoning text in `metadata.thinking`, streamed or not, and streams it as thinking chunks. It keeps the OpenRouter `reasoning_details` array in `metadata.reasoning_details`. For each message or stream delta, it uses text from those details when present, then falls back to `reasoning` (vLLM, OpenRouter) or `reasoning_content` (earlier vLLM, SGLang, DeepSeek). Final streamed thinking includes the same text the driver emitted, in order. `usage.completion_tokens_details.reasoning_tokens` maps to `tokens.thinking_tokens`.

### OpenAI-compatible text content

The OpenAI-compatible driver sends system and user content as a content part array. An endpoint that accepts only string content takes the driver option `text_content: string`, set on the provider entry's `driver.options` or the route's options: a message whose every part is text is sent as its joined text, and a message carrying an image keeps its part array. Assistant and tool content is a string either way. An omitted option or an explicit `false` in the driver context uses the default `parts` format. Other values outside `parts` and `string` fail with `invalid_request` before HTTP. String content carries no `cache_control`, so a cache marker after such a message sets no breakpoint.

### OpenAI-compatible system placement and reasoning replay

Set these options on each provider's `driver.options` or the selected route. Both
generation and structured output read the same options. Omission or explicit
`false` uses the default. Invalid values fail before HTTP.

| Endpoint contract | `system_placement` | `reasoning_replay` |
| --- | --- | --- |
| Strict Chat Completions (default) | `preserve` | `none` |
| Single system turn and native vLLM reasoning | `leading` | `reasoning` |
| Single system turn and a template reading reasoning_content | `leading` | `reasoning_content` |
| OpenRouter with opaque details | `preserve` | `reasoning_details` |

`preserve` keeps each system and developer message in place as a system message.
`leading` collects non-positional system messages and leading developer messages
in one initial system message, including instructions between a call and its
result. Positional notes and later developer instructions stay in user turns.
Developer text is wrapped in `<developer-instruction>`.

`none` omits all reasoning fields, including legacy top-level details. Routes
that previously relied on those details must opt into `reasoning_details`.
This mode preserves non-stale detail arrays verbatim. For non-Claude models
without details it falls back to `reasoning` on active tool calls.

The two plaintext modes replay only the current user turn's tool calls. They
accept explicit wire fields or `metadata.thinking` with `thinking_kind: text`.
Stale reasoning, summaries, progress and withheld blocks are excluded.
Tool-result images or steering following a result keep the round active.
A serving template can independently filter reasoning after a later user
message. Check the rendered prompt when enabling replay on that route.

### Thinking block binding

Claude and Bedrock store each response's `thinking` blocks as `{ type, thinking, signature }` and `redacted_thinking` blocks as `{ type, data }` in `metadata.thinking_blocks`, in response order (Bedrock: replayed as `reasoningContent.reasoningText` and `reasoningContent.redactedContent`). A response that is thinking, then at most one text block, then tool calls replays in that order with no record. Any other response, such as thinking between text and tool calls, also carries `metadata.content_positions` and a `position` on each thinking block; a host that stores `content_positions` next to `thinking_blocks` on the assistant row (or the first function call row of the response when it has no text) gets the response order back, with each visible text block separate, as long as the calls of that response are consecutive function call rows, which consolidate into one assistant turn. A function result between those rows splits the turn, and the order is then not rebuilt across the split. Each emitted assistant turn drops trailing thinking, including turns assembled from rows without positions. Whitespace-only text blocks of a recorded response are not rendered: the API compares neither those nor the outer whitespace of a text block, so leaving them out changes no prefix. Rows without `content_positions`, including every row stored before it existed, replay as all the thinking blocks of the row, then its text as one block, then its calls; so do rows whose text, apart from outer whitespace, no longer equals the recorded text. A recorded call the conversation no longer holds leaves the layout, and the thinking behind the last remaining text or call is not replayed: it led to that call, and an assistant turn cannot end in it. `thinking.discard_calls` applies the same rule to a response's metadata for a caller that discards its calls. Positions never reach the wire, and other drivers ignore them. Claude replays each block unchanged except for fields an earlier stored shape carried that its type does not accept (`data` on `thinking`, `thinking` and `signature` on `redacted_thinking`). A Claude thinking block is bound to the conversation that produced it: the top-level system prompt, the tools, and every earlier message. After an agent handoff, a prompt or tool change, or a history edit, models that enforce the check reject a request that replays such a block with a 400.

When a request replays at least one thinking block and sends a thinking object of type `adaptive` or `enabled` (a positive thinking_effort, or `thinking = always` at any effort), the driver sets `thinking.block_binding.prefix_mismatch_behavior = "drop_block"` and adds the `thinking-binding-controls-2026-08-01` beta. The API then drops the first mismatched block and every later thinking block instead of rejecting the request. The drop applies to that request only and the history keeps the blocks, so after one change to the system prompt, tools or an earlier message, every later request again drops every thinking block from the first one bound to the old prefix onward, until the history before the change no longer carries thinking blocks; such conversations continue without that earlier reasoning, and `metadata.input_transformations` shows the drops on every response. Setting `prefix_mismatch_behavior` also opts the request into enforcement: on models that enforce the check only for organizations created on or after 2026-08-31, an older organization's mismatched blocks reached the model before and are now dropped. A `block_binding` the thinking object already carries is kept as set, and any request whose thinking object carries `block_binding` sends the beta. The Claude driver sends one `anthropic-beta` header: the configured `beta_features`, then the betas of a configured `anthropic-beta` context header (any letter case), then request betas, each named once. Bedrock appends the beta to the `anthropic_beta` list of `additionalModelRequestFields` and `/input_transformations` to `additionalModelResponseFieldPaths`, each named once. Plain generation and structured output behave the same. The driver decides the binding after merging `options.request`, from the thinking object as sent: a `request.thinking.type = "between_tools"` gets no binding and no beta, and a `request.thinking.block_binding` is kept as set and sends the beta.

A request without a thinking object (`adaptive` or `budget` at zero or absent effort, or `thinking = "none"`) carries no binding: `block_binding` exists only inside an adaptive or enabled thinking object, and the driver never turns thinking on to carry it, since on several models an omitted thinking object means no thinking. Such a request replays its blocks unbound, so keep that conversation append-only. `always` is the form that carries the binding at zero effort.

A message whose `metadata.stale_thinking` is true carries blocks the caller knows are bound to another prefix (`mark_stale_thinking`, which the agent runner calls). Claude and Bedrock remove those blocks when the final thinking object, after `options.request` and for that route, cannot carry a binding, so the request succeeds and later requests do not repeat a rejection. An adaptive or enabled thinking object keeps them, bound with `drop_block`. Only the request changes; the stored history keeps its blocks.

Claude Sonnet 5.5 `thinking.type = "between_tools"` rejects `block_binding`, so a between_tools request has no drop_block recovery for blocks nothing marks as stale. Routes that must survive agent handoffs or history edits use `thinking: always` with a low default effort (`options.thinking_effort: 10`, the `low` level; 20 through 50 map to `medium`); keep between_tools for append-only routes. between_tools also rejects the `xhigh` and `max` levels (thinking_effort 80 and above) and per-message effort changes.

Responses to a bound request report each dropped block in `metadata.input_transformations`, for example `{ type = "thinking_dropped", path = "messages.1.content.0", reason = "prefix_binding_mismatch" }`. `prefix_binding_mismatch` means the conversation before the block changed; `model_binding_mismatch` means the conversation moved to a model that cannot read the block. Other values exist and later checks add more, for example the reason `organization_binding_mismatch` (a block from another organization) and the entry type `thinking_mismatch_allowed` (a block that failed the check but still reached the model); ignore entry types and reasons you do not recognize. An empty array means nothing was dropped. Streaming Claude responses report the array from `message_start`. After a mid-stream server-side fallback the API sends the final array again in the closing `message_delta`, in a location that is not documented; the driver does not capture that final array yet, so such a stream reports the array from `message_start`. Bedrock reports it from `messageStop`.

Model switches and fallbacks need no client-side handling: the API drops blocks the target model cannot read, so the drivers pass every block back unchanged. Prefix changes are different: keeping the system prompt, tools and earlier messages append-only is what keeps earlier reasoning in use.

The binding controls are a beta on the Claude API, Claude Platform on AWS, Amazon Bedrock and Google Cloud Vertex AI; Microsoft Foundry is unconfirmed. An endpoint that rejects the beta fails the request with its own error.

### Timeout

Every driver accepts `timeout` as seconds (a number or numeric string such as
`"90"`) or a duration string such as `"20m"`. The timeout covers the whole HTTP
request, including reading a streamed response. It is not an idle timeout
between chunks. Nil, empty and unset values fall through to the next level;
invalid or non-positive values return `invalid_request` with the value and source.
Precedence is:

1. Call `options.timeout` (or the route's `options.timeout` default).
2. Route `context.timeout`.
3. The provider's `driver.options.timeout`, then its `timeout_env` reference,
   then the driver's environment variable (`ANTHROPIC_TIMEOUT`, `BEDROCK_TIMEOUT`,
   `OPENAI_TIMEOUT`, `OPENAI_COMPAT_TIMEOUT`, `VERTEX_AI_TIMEOUT`, or `GEN_AI_TIMEOUT`).
4. The client's 600-second default for generation and structured output.

TypeSafe evaluation uses the same precedence with `TYPESAFE_TIMEOUT` and a
60-second default. Each HTTP retry gets its own request timeout;
`deadline_ms` caps the remaining time across retries and fallback routes.
Each request uses the smaller of its configured timeout and the remaining
deadline, including when the timeout is a duration string.

### Retry

Drivers retry transient failures (connection errors, 408, 409, 425, 429, 5xx) with exponential backoff before any response body is read, so a streamed response is never replayed. Health probes (`status`) always send a single request.

```lua
llm.generate(builder, {
    model = "claude",
    retry = { attempts = 3, backoff_ms = 500 }  -- retries after the first attempt; backoff doubles each time
})
```

A per-call `retry` replaces the provider policy, which is set in the provider entry's `driver.options.retry` or in a resolved provider's `context` and reaches the driver through its context. `attempts` is capped at 10 and `backoff_ms` at 60000.

Retries stay on one route. Moving to other routes and models is [Fallback](#fallback); a call's `deadline_ms` also stops a retry whose backoff would end past the deadline.

### Prompt cache lifetime

`cache_ttl` asks the provider to keep the cached prompt prefix of `llm.generate` and `llm.structured_output` calls for a lifetime. `llm` hands any non-empty string to the driver, and each driver accepts the lifetimes its provider offers; a value that is not a non-empty string fails with `invalid_request` before any driver runs. A route's `options.cache_ttl` is the default for that route, and a call's `cache_ttl` replaces it.

The Claude driver accepts `"5m"`, the default, and `"1h"`, and puts the lifetime on every cache breakpoint of the request, so one request never mixes lifetimes; `"5m"` and an unset value send no `ttl`, leaving the request unchanged. Any other value fails with `invalid_request` before the provider request; with the default `fallback_on` the call does not move to a fallback route. The other drivers do not use the option yet and send their requests without it; Bedrock cache points keep their default lifetime. `llm.evaluate` on [OpenAI Decisions](#openai-decisions) rejects `cache_ttl` like any other option it does not support, so keep a route default out of models that serve evaluations.

```lua
llm.generate(builder, { model = "claude", cache_ttl = "1h" })
```

The lifetime counts from the start of the request that writes or reads the entry, and every cache read restarts it, so requests sharing a prefix that start less than five minutes apart keep the default cache warm. A one-hour entry costs more to write than a five-minute one: it pays off when requests sharing a prefix start five to sixty minutes apart, such as an agent waiting on a long tool call or on a user's reply, and only adds cost otherwise. The lifetime applies to what a request writes: the prefix it reads from the cache is not rewritten and keeps the lifetime it was written with, so set the lifetime from the first request of a conversation.

`tokens.cache_write_by_ttl` breaks `cache_write_tokens` down by lifetime, such as `{ ["5m"] = 120, ["1h"] = 4800 }`, because providers bill each lifetime at its own rate. Only lifetimes with writes appear, and the field is absent when the response carries no breakdown. The Claude driver reads every per-lifetime count the API reports.

### Response Format

```lua
-- result structure:
{
    result = "Generated text...",
    tool_calls = {
        {id = "call-123", name = "get_weather", arguments = {location = "Tokyo"}}
    },
    tokens = {
        prompt_tokens = 100,
        completion_tokens = 50,
        thinking_tokens = 0,
        total_tokens = 150,
        cache_read_input_tokens = 0,
        cache_creation_input_tokens = 0
    },
    finish_reason = "stop",  -- "stop" | "length" | "filtered" | "tool_call" | "error"
    metadata = {},
    usage_record = {usage_id = "..."}
}
```

## Prompt Builder

```lua
local prompt = require("prompt")

local builder = prompt.new()
    :add_system("You are a helpful assistant")
    :add_user("What is Lua?")
    :add_assistant("Lua is a lightweight scripting language...")
    :add_user("Tell me more")
    :add_developer("Keep responses concise")

local result = llm.generate(builder, {model = "claude"})
```

### Multi-modal Content

```lua
builder:add_message(prompt.ROLE.USER, {
    prompt.text("What's in this image?"),
    prompt.image("https://example.com/image.jpg", "image/jpeg")
})

-- Base64 images
builder:add_message(prompt.ROLE.USER, {
    prompt.text("Describe this"),
    prompt.image_base64("image/png", base64_data)
})
```

### Function Calls and Results

```lua
builder:add_function_call("get_weather", {location = "Tokyo"}, "call-123")
builder:add_function_result("get_weather", '{"temp": 22}', "call-123")
```

### Cache Markers

```lua
builder:add_system("Long system prompt...")
builder:add_cache_marker("system_cache")
builder:add_user("Question")
```

Every marker of a request gets the lifetime the call's `cache_ttl` sets (see [Prompt cache lifetime](#prompt-cache-lifetime)).

### Positional Notes

A system or developer message with `metadata.preserve_position = true` is a positional note. It stays at its conversation position on every driver and is never merged with neighbouring messages:

- Claude and Bedrock append it as text blocks after the content of the user turn it follows (including a turn of tool results). At the start of the conversation or after an assistant turn it opens a new user turn; it is never merged into earlier blocks. The top-level system prompt never contains it.
- Google sends it as a user turn; `systemInstruction` holds only ordinary system messages.
- OpenAI Responses keeps it in `input`; OpenAI-compatible keeps it as a `system` message in place.

A positional note travels with the message it follows. Slicing a history (compaction, windowing) keeps or drops the note together with that message; a slice that keeps the note but drops its user turn renders the note as a user turn of its own, which changes the prefix from that point.

Per-turn and per-step context (current time, recalled memory, lifecycle notes) belongs in positional notes written once and persisted in the history. A note that is sent once and then removed, rebuilt or moved, and any change to the top-level system prompt, the tools or an earlier message, changes the provider prefix: the prompt cache restarts from that point and every later thinking block is invalidated (the provider rejects or drops it), not only cached.

```lua
builder:add_user("What is on my calendar?")
builder:add_system("The current date and time is Tuesday, November 3, 2026 at 09:41 UTC.",
    { preserve_position = true })
```

Developer messages, positional or not, render the same way on Claude and Bedrock: each text part becomes its own text block, `<developer-instruction>` + text + `</developer-instruction>`, after the content of the user turn it follows, or a new user turn at the start or after an assistant turn. The wrapper tells the model host guidance apart from the user's prose. Positional system notes render as plain text. Existing blocks are never edited, so the rendering does not depend on where cache markers sit.

Claude developer messages render as separate wrapped user text blocks, and Bedrock sends them as user text instead of `system` blocks. A Claude or Bedrock conversation with developer messages stored before this change therefore renders a different prefix once after upgrading: its cache restarts and thinking blocks bound to the old prefix no longer match. The provider rejects such blocks unless the request lets it drop them; hosts that keep thinking blocks across the upgrade strip them with `drop_stale_thinking`.

### Tool Additions

A conversation can offer tools that were not available at its start. `options.tools` always carries the full current list. The function result that made tools available names them in `metadata.tool_additions`, and the caller passes `expect_tool_additions = true` on every request of such a conversation, from the first one:

```lua
builder:add_function_result("load", "loaded", "call_1", { metadata = { tool_additions = { "pack_tool" } } })
local result = llm.generate(builder, { model = "claude", tools = tools, expect_tool_additions = true })
```

A route that declares `deferred_tools: true` uses this to keep the request prefix, and with it the prompt cache and earlier thinking blocks, unchanged when a custom tool appears. Claude sends the announced custom tools with `defer_loading` after the tools offered from the start and one reserved deferred tool, renders the announcing result as `tool_reference` blocks, and moves its text into a `<name> result: <text>` block after the tool results of that round. Native Claude tools are sent eagerly. Announcing a native tool changes the cached prefix and marks earlier thinking blocks stale. Without the route fact or without the option the request is built as before. Drivers that cannot honor `deferred_tools: true` reject it; they ignore `tool_additions` and send the full tool list.

### Tool Call IDs

History moves between providers, so a call id can be foreign to the provider a request goes to. Each driver sends ids it accepts unchanged and translates the others, on the call and its result alike, into `tool-` plus a sha256 digest of the id. The translation is the same on every request, because the id is part of the prefix, and the stored history keeps the original.

| Driver | Limits on the wire |
|---|---|
| Claude | `[a-zA-Z0-9_-]+` |
| Bedrock | `[a-zA-Z0-9_-]+`, 64 characters |
| OpenAI (Responses) | 64 characters |

OpenAI-compatible endpoints differ and send ids unchanged. Google matches results to calls by the provider's own id or by name.

### Blank Content

One rule decides what is blank: text with no non-whitespace character.

- Blank text in user, system and developer messages never reaches a driver. A message left with no content goes entirely, and an image beside blank text stays. Tool results are sent as they are.
- An assistant turn, after consolidating its assistant and function call rows, with no visible text and no call renders as nothing on every driver, its thinking blocks included. Claude invents no text for it. Inside a turn that stays, whitespace-only assistant text is not rendered either, on any driver and whether or not the row has a recorded layout; text with something visible keeps its outer whitespace.

A stored conversation with such a row renders a different prefix once after upgrading (Claude sent the text `intercepted`, Bedrock the thinking blocks alone, OpenAI-compatible an empty assistant message): its cache restarts from that row and later thinking blocks no longer match. A stored row with whitespace-only text beside a call also renders differently once after upgrading: its prompt cache restarts one time from that row, while thinking blocks stay valid, because the API does not compare whitespace-only text blocks.

A request whose mapped conversation is empty fails with `invalid_request` before any HTTP request on Claude, Bedrock, Google and OpenAI. A system-role note as the only content stays a valid request on OpenAI, as does any system message on OpenAI-compatible.

### Thinking Blocks

Assistant and function call messages carry provider reasoning in `metadata.thinking_blocks`. Each block is bound to the prefix before it and chained to the previous block, so blocks can be dropped only from the front of the history. `drop_stale_thinking` takes a predicate that reports whether a message's blocks are still valid and removes the blocks of every message up to and including the last one the predicate rejects:

```lua
local builder, err = builder:drop_stale_thinking(function(msg)
    return msg.metadata.prefix_fingerprint == current_fingerprint
end)
```

`mark_stale_thinking` takes the same predicate and sets `metadata.stale_thinking` on copies of every message that carries blocks, up to and including the last one the predicate rejects. Call it after `drop_stale_thinking` to mark the current round's stale blocks, which that call keeps; the driver removes marked blocks when the request cannot bind them.

An empty `thinking_blocks` list counts as no blocks; messages without blocks are not consulted. The current round, the last assistant turn while the request continues it, is never stripped and never consulted: the provider requires the final assistant turn of a tool round to keep its thinking. The round continues while only its function results and user content that joins the tool-result turn follow it (a steering message, a developer or positional note, or the image message `get_messages` inserts after a tool result with `_images`). User content after the turn with no function result in between ends it: a user message, a developer message or a positional system note, which drivers render as a new user turn. Ordinary system messages, which drivers hoist into the top-level system, and cache markers do not. Stale blocks in the current round are left to the provider's own drop-on-mismatch handling, or to the driver when they are marked and the request cannot bind them; once a later assistant turn exists, or the turn is answered without tools and a user message follows, it is strippable like any other. An assistant turn is the run of assistant and function call messages, with cache markers and hoisted system messages transparent to the turn. If a turn whose blocks would be removed still has a function call without a result (a function call message or a `function_call` content part), the call fails and leaves the history unchanged: the provider needs those blocks to continue the tool round.

### Builder Operations

```lua
local messages = builder:get_messages()
local cloned = builder:clone()
builder:clear()

-- Initialize with existing messages
local builder = prompt.new(existing_messages)
local builder = prompt.with_system("System prompt")
```

### Roles and Content Types

```lua
prompt.ROLE = {
    SYSTEM, USER, ASSISTANT, DEVELOPER,
    FUNCTION_CALL, FUNCTION_RESULT, CACHE_MARKER
}
prompt.CONTENT_TYPE = {TEXT, IMAGE}
```

## Tool Calling

```lua
local result = llm.generate(builder, {
    model = "claude",
    tools = {
        {
            name = "get_weather",
            description = "Get current weather for a location",
            schema = {
                type = "object",
                properties = {
                    location = {type = "string", description = "City name"}
                },
                required = {"location"}
            }
        }
    },
    tool_choice = "auto"  -- "auto" | "none" | "any" | "tool_name"
})

if result.tool_calls and #result.tool_calls > 0 then
    for _, call in ipairs(result.tool_calls) do
        -- call.id, call.name, call.arguments
    end
end
```

A tool needs a `name` and a `schema`; `description` is optional, and every driver sends a
tool without one with the description field omitted.

Wippy v0.3.63a and later preserve explicit null tool arguments as `json.null`
when reading and replaying calls. To send a schema with a particular property
order, pass `schema = json.raw(schema_text)`. Earlier runtimes use their
existing JSON decoder and support table schemas.

Tool calls with malformed JSON arguments retain the original string in `arguments` and
`raw_arguments`, with the decoder diagnostic in `arguments_error`. These optional fields
are absent on valid calls. Hosts must reject calls with `arguments_error` through their
tool-result error path rather than execute them.

## Structured Output

```lua
local result, err = llm.structured_output(schema, "Extract info about John", {
    model = "claude"
})
-- result.result contains the parsed object matching the schema
```

OpenAI models require all properties in `required`, use `type = {"string", "null"}` for optional fields, and set `additionalProperties = false`.

## Embeddings

```lua
-- Single text
local result, err = llm.embed("Hello world", {model = "text-embedding-3-small"})
-- result.result = {0.123, 0.456, ...}

-- Multiple texts
local result, err = llm.embed({"Hello", "World"}, {
    model = "text-embedding-3-small",
    dimensions = 256
})
-- result.result = {{...}, {...}}
```

## Typed evaluation

`llm.evaluate(state, questions, options)` asks a model to assess a string or JSON-compatible state against independent named questions. It returns model-estimated probabilities, not generated text or a new application state. Your code chooses thresholds, validates business rules, and takes actions. `choice` is categorical, `predicate` is a probability that a statement holds, and `score` is an ordinal rubric (not an arbitrary numeric/reward score).

```lua
local result, err = llm.evaluate(conversation, {
    intent = {
        type = "choice",
        instructions = "Which queue owns this conversation",
        domain = {
            billing = "Payments, refunds and invoices",
            technical = "Bugs, outages and integrations",
            other = "None of these"
        }
    },
    resolved = {
        type = "predicate",
        instructions = "The customer considers the issue closed"
    },
    mood = {
        type = "score",
        instructions = "Emotional temperature of the customer",
        domain = {"calm", "frustrated", "angry"}
    }
}, {model = "jev"})
```

`state` is input context, not a state-machine state. The model sees every question against that same context; answers are not a joint distribution or a guaranteed consistent assignment. Slot keys are caller identifiers and are never shown to the model. A `choice` domain is an array of unique option names or a map of option to description; include `other` when none may fit. A `score` domain is an ordered array of at least two level descriptions; a `predicate` domain is optional and describes the `yes` and `no` outcomes. A predicate is not a boolean: apply a domain-specific threshold in code.

### Readings

```lua
-- result.result structure:
{
    intent = {
        type = "choice",
        choice = "technical",
        probabilities = {billing = 0.08, technical = 0.85, other = 0.07},
        confidence = 0.82   -- provider-specific certainty statistic, if supplied
    },
    resolved = {
        type = "predicate",
        probability = 0.92
    },
    mood = {
        type = "score",
        score = 2.6,                       -- expected 1-based level index, NOT a physical quantity
        level = 3,                         -- 1-based index of the highest-probability level
        probabilities = {0.05, 0.3, 0.65}, -- aligned with the declared domain
        confidence = 0.78                 -- not interchangeable across providers
    }
}
```

`result.result` holds the readings; the raw evaluator contract uses `result.readings`. Preserve the full distributions: an expected ordinal score can hide ambiguity between very different levels. Confidence is a provider-defined statistic derived from a distribution; do not transfer a confidence threshold between models without evaluation. Calibration is an empirical property of a model on your own data, not guaranteed by this contract.

### Registering an evaluation model

```yaml
entries:
  - name: jev
    kind: registry.entry
    meta:
      type: llm.model
      name: jev
      title: Jev (System One)
      class: [evaluate]
      capabilities: [evaluate]
      priority: 100
    providers:
      - id: wippy.llm.typesafe:provider
        provider_model: jev-latest
```

The module ships the `wippy.llm.typesafe:provider` entry bound to its driver and credential variables. Driver env vars: `TYPESAFE_API_KEY`, `TYPESAFE_BASE_URL` (default `https://api.typesafe.ai/v1`), `TYPESAFE_TIMEOUT`.

### OpenAI Decisions

The native OpenAI provider also implements `evaluate` through
[`POST /v1/decisions`](https://developers.openai.com/api/docs/guides/decisions).
It uses the same questions and readings as the TypeSafe evaluator. A direct
call uses your OpenAI credentials and skips model discovery:

```lua
local result, err = llm.evaluate("Export fails in Safari but works in Chrome.", {
    severity = {
        type = "score",
        instructions = "How severe is this issue?",
        domain = {
            "Cosmetic: appearance only; no lost functionality",
            "Workaround available: a task fails, but another way works",
            "Fully blocked: a task fails with no workaround"
        }
    }
}, {
    model = "gpt-6-luna",
    provider_id = "wippy.llm.openai:provider"
})
if err then
    return nil, err
end
local severity = result.result.severity
-- severity.score is the expected 1-based level index.
-- severity.level is the highest-probability 1-based level index.
-- severity.probabilities preserves the distribution over all three levels.
```

For model discovery, register a model with `class: [evaluate]`,
`capabilities: [evaluate]`, and a provider mapping to
`wippy.llm.openai:provider` with `provider_model: gpt-6-luna`, following the
registration example above. Credentials and transport settings are shared with
the native OpenAI provider: `OPENAI_API_KEY`, `OPENAI_BASE_URL`,
`OPENAI_ORGANIZATION`, and `OPENAI_TIMEOUT`. The base URL defaults to
`https://api.openai.com/v1`; evaluation sends a nonstreaming `/decisions` request.
Per-call options support `timeout`, `retry`, and an explicitly supplied
`safety_identifier` of at most 128 bytes. The actor ID used by Wippy's usage
tracking is not automatically sent as a safety identifier. Generation options
such as temperature, tools, and streaming are rejected for evaluation.

The adapter sends a string state as text and serializes a table state as JSON
text. Table instructions are also serialized as JSON text. Slot keys stay local;
the request uses generated question names and maps answers back to your keys.
Predicate `domain.yes` and `domain.no` descriptions are included in the question
instructions. Choice domains support between 2 and 255 string options. Score
domains retain their declaration order: OpenAI's zero-based expected score is
shifted by one to match Wippy's existing reading contract. Confidence remains a
provider-specific statistic; choose thresholds using labeled examples from your
own application.

Every declared question must receive a valid answer. A refusal fails the whole
evaluation with a `content_filtered` provider error; malformed or incomplete
answers fail with a `model_error`. The adapter never returns partial readings as
a successful result. Independent questions can share one request; a question
that depends on another answer needs a later call.

This adapter supports the existing text/JSON evaluation contract. Images inside
a JSON table are treated as text; image evaluation needs a separate typed input
extension. The Decisions API is currently in public beta and the official guide
lists `gpt-6-luna` as its supported model. OpenAI bills this endpoint for input
tokens only; reported token usage is preserved for accounting. Availability,
pricing, and limits should be checked in the official guide before rollout.
Configure usage-tracker pricing for the Decisions endpoint when registering an
evaluation model; generation prices for the same model name can differ. The raw
provider usage remains in `result.metadata.usage`, while normalized token
categories keep uncached input, cache reads, and cache writes disjoint.

The optional live test runs only with `ENABLE_DECISIONS_INTEGRATION_TESTS=true`
and valid OpenAI credentials. The regular suite uses fixtures and mocked HTTP;
it does not require a paid API call.

## Streaming

```lua
local result = llm.generate(builder, {
    model = "claude",
    stream = {
        reply_to = process.self(),
        topic = "llm_stream",
        buffer_size = 10
    }
})

-- Receive chunks via process messages
local ch = process.listen("llm_stream")
while true do
    local chunk = ch:receive()
    if chunk.type == "chunk" then
        io.write(chunk.content)
    elseif chunk.type == "thinking" then
        -- reasoning content
    elseif chunk.type == "tool_call" then
        -- chunk.name, chunk.arguments (JSON text), chunk.id
    elseif chunk.type == "done" then
        break
    elseif chunk.type == "error" then
        break
    end
end
```

A `tool_call` chunk is sent once per completed call. Its `arguments` is the JSON text of the
call's arguments: the text the provider streamed (OpenAI, OpenAI-compatible, Claude, Bedrock), or
the encoded arguments object (Google). Malformed text arrives as the provider sent it. The call in
the result carries the decoded `arguments`, with `raw_arguments` and `arguments_error` for
malformed text (see [Tool Calling](#tool-calling)).

### Cancellation

`cancel` takes a channel; closing it cancels the in-flight provider call, which
aborts its HTTP request. The call returns promptly with
`finish_reason = "cancelled"` and `result` set to the text streamed so far. With
`cancel` set, a streamed call is relayed through the calling process, so it must
run inside a process.

```lua
local result = llm.generate(builder, {
    model = "claude",
    stream = { reply_to = process.self(), topic = "llm_stream" },
    cancel = turn_cancel
})
```

### Output Library

```lua
local output = require("output")

-- Create streamer for sending chunks
local streamer = output.streamer(pid, "topic", buffer_size)
streamer:send_content("Hello")
streamer:send_thinking("Reasoning...")
streamer:send_tool_call("tool_name", '{"arg":"val"}', "call-id")
streamer:send_error("server_error", "Something failed")
streamer:send_done({usage = output.usage(100, 50, 0, 0, 0)})

-- Buffered streaming
streamer:buffer_content("partial ")
streamer:buffer_content("text...")
streamer:flush()
```

## Model Discovery

```lua
local models = llm.available_models()
local vision_models = llm.available_models(llm.CAPABILITY.VISION)
local tool_models = llm.available_models(llm.CAPABILITY.TOOL_USE)

local classes = llm.get_classes()

local status, err = llm.status({model = "claude"})
-- {success = true, status = "healthy", message = "..."}
```

### Capabilities

```lua
llm.CAPABILITY = {
    GENERATE = "generate",
    TOOL_USE = "tool_use",
    STRUCTURED_OUTPUT = "structured_output",
    EMBED = "embed",
    EVALUATE = "evaluate",
    THINKING = "thinking",
    VISION = "vision",
    CACHING = "caching"
}
```

## Error Handling

```lua
local result, err = llm.generate("Hello", {model = "claude"})
if err then
    print(err:message(), err:kind(), err:retryable())
    local details = err:details()
end
```

Calls return failures as the second value, using native `errors` values. Provider
errors retain their kind, retryability, and details. `tostring(err)` and
`err:message()` contain the display message, including the route summary when
several candidates fail. The summary retains the last provider error's metadata.
Provider invocation failures without a summary return the original native error.
Provider opening failures retain their metadata and the `Failed to open provider:`
message prefix. Registry lookups, contract discovery, and binding opening preserve
native causes through the actual discovery path, including their existing message
prefixes. A native catalog failure is propagated rather than reported as a missing
model or class.

Invalid inputs and route configuration use `errors.INVALID`; missing models,
classes, and pinned routes use `errors.NOT_FOUND`. Internal failures use
`errors.INTERNAL`. These API-created failures are non-retryable. Provider
implementations that return only a string produce `errors.UNKNOWN`, with that
same message and no inferred retry policy.

When a bound model resolver ends in an error and discovery finds no model either,
the failure stays `errors.NOT_FOUND`, and `err:details().resolver_kind` is the kind
of the resolver's error. An `errors.NOT_FOUND` or `errors.UNAVAILABLE` error of the
resolver also supplies the message; every other kind keeps the standard message.

### Error Types

```lua
llm.ERROR_TYPE = {
    INVALID_REQUEST = "invalid_request",
    AUTHENTICATION = "authentication_error",
    RATE_LIMIT = "rate_limit_exceeded",
    PAYMENT_REQUIRED = "payment_required",
    SERVER_ERROR = "server_error",
    CONTEXT_LENGTH = "context_length_exceeded",
    CONTENT_FILTER = "content_filtered",
    TIMEOUT = "timeout_error",
    MODEL_ERROR = "model_error",
    NETWORK_ERROR = "network_error"
}
```

These are the types drivers report (`output.ERROR_TYPE`). A driver error keeps its type in `details.error_type`, which fallback decisions use; the stdlib error kind alone cannot tell `context_length_exceeded`, `content_filtered` and `invalid_request` apart.

A structured output failure after the provider answered (a refusal, a reply that
is not JSON, a missing tool call) carries that reply's usage in `details.tokens`
and its normalized `details.finish_reason`. Callers can recognize output-limit
truncation from `details.finish_reason = "length"`. The reply follows the existing
decoding and validation rules, preserving success or failure, error kind,
retryability, message and existing details. Claude's native structured mode
continues to reject replies marked `max_tokens`, including parseable JSON.

A failure without a provider reply (transport, HTTP error status) adds neither
field. Existing detail fields and caller metadata take precedence when a key
is already present.

HTTP 402 and HTTP 429 with an `insufficient_quota` machine code or type report non-retryable `payment_required` errors. These errors still advance to the next fallback candidate by default. Ordinary HTTP 429 responses remain retryable `rate_limit_exceeded` errors; message text alone does not identify exhausted quota.

## Registering Models

The entry keeps metadata, limits, pricing and a `providers` list. Routes are tried by descending `priority` when a call fails (see [Fallback](#fallback)); a single route behaves as before. Put connection and transport settings (API keys, base URL, timeout, retry, headers) in `context`, and request defaults in `options`.

```yaml
entries:
  - name: claude-sonnet
    kind: registry.entry
    meta:
      type: llm.model
      name: claude-sonnet
      title: Claude Sonnet 5
      class: [fast, chat]
      capabilities: [generate, tool_use, vision, thinking, caching]
      priority: 100
    providers:
      - id: wippy.llm.claude:provider
        provider_model: claude-sonnet-5
        thinking: always
        sampling: false
        forced_tool_choice: true
        structured_output: native
        context:
          timeout: 120
        options:
          thinking_effort: 40
    max_tokens: 1000000
    output_tokens: 128000
    pricing: { input: 2, output: 10 }
    metadata: { tier: standard }
```

`metadata` is an open table for catalog annotations. Discovery copies it onto the model card unchanged as `card.metadata`, an empty table when the entry declares none; `llm` itself does not read it.

Additional model entries can use these routes with the same top-level structure. Limits and pricing should reflect your provider's current offering.

```yaml
# Claude Opus 5.5
providers:
  - id: wippy.llm.claude:provider
    provider_model: claude-opus-5-5
    thinking: always
    sampling: false
    forced_tool_choice: false
    structured_output: native
    options:
      thinking_effort: 60
```

```yaml
# Claude Sonnet 5.5 with thinking between tool calls only, set on the wire;
# between_tools carries no block binding, so keep this route's histories append-only
providers:
  - id: wippy.llm.claude:provider
    provider_model: claude-sonnet-5-5
    thinking: always
    sampling: false
    structured_output: native
    options:
      request:
        thinking: { type: between_tools }
```

```yaml
# Claude Haiku 4.5: absent facts retain the driver's budget-thinking defaults
providers:
  - id: wippy.llm.claude:provider
    provider_model: claude-haiku-4-5-20251001
    options:
      temperature: 0.7
```

```yaml
# OpenAI reasoning model
providers:
  - id: wippy.llm.openai:provider
    provider_model: gpt-5-mini
    thinking: adaptive
    sampling: false
    options:
      thinking_effort: 50
```

```yaml
# Claude via Bedrock, using an inference profile
providers:
  - id: wippy.llm.bedrock:provider
    provider_model: us.anthropic.claude-sonnet-4-6
    thinking: adaptive
    sampling: true
    context:
      timeout: 120
      retry: { attempts: 3 }
    options:
      thinking_effort: 50
```

The reserved route keys are `id`, `provider_model`, `context`, `options`, `priority`, and the four facts above. Custom model resolvers return the same card and route structure.

### Model Classes

```yaml
entries:
  - name: fast_class
    kind: registry.entry
    meta:
      type: llm.model.class
      name: fast
      title: Fast Models
      comment: Optimized for speed
```

## Fallback

When a call fails, it can move on to other routes and models. The candidates of a call are:

1. The routes of the resolved card, by descending `priority`. A route without one counts as 0 and equal priorities keep list order. These serve the same model through other endpoints.
2. For a class request, the remaining models in that class, by descending model `meta.priority`, with each model's routes tried before moving to the next model. Existing `meta.class` membership and provider configuration are sufficient; callers keep using `model = "class:premium"` (or a bare class name when no model has that name).
3. The routes of each model in the first card's `fallback` list, in order. A reference is a model name or `class:<name>` (the top model of that class). It is resolved only when the chain reaches it, through the bound model resolver if there is one. A card is tried once, and the `fallback` list of a fallback card is not followed. At most 4 provider candidates are tried per call, sharing the same deadline.

An exact model name does not acquire fallback models from its class membership. A per-call `fallback` list replaces automatic class fallback and the card's list; `fallback = false` disables all fallback. A bound model resolver remains authoritative: if it returns a card for a class, registry models are not appended to its selection. `llm.resolve_model` still returns one card for discovery callers.

```yaml
- name: claude-sonnet-4-6
  kind: registry.entry
  meta:
    type: llm.model
    name: claude-sonnet-4-6
    class: [balanced]
    capabilities: [generate, tool_use, vision, structured_output]
    priority: 100
  providers:
    - id: wippy.llm.claude:provider
      provider_model: claude-sonnet-4-6
      priority: 100
    - id: wippy.llm.bedrock:provider          # the same model through another endpoint
      provider_model: us.anthropic.claude-sonnet-4-6
      priority: 50
  fallback: [gemini-pro, class:fast]          # other models, in order
  fallback_on: [rate_limit_exceeded, payment_required, server_error, timeout_error, network_error]
```

Whether a failure moves the call on depends on its error type and on the candidate:

| Error type | First candidate | Later candidates |
|---|---|---|
| `rate_limit_exceeded`, `payment_required`, `server_error`, `timeout_error`, `network_error` | next (the default `fallback_on`) | next |
| `authentication_error`, `model_error`, `context_length_exceeded` | next only when listed in `fallback_on` | next |
| `invalid_request`, `content_filtered` | next only when listed in `fallback_on` | stop |
| an error without a type | stop | stop |

`fallback_on` replaces the default set only when it names at least one type; an empty list counts as unset.

For a class request, `authentication_error`, `model_error`, and `context_length_exceeded` can also advance past the first candidate: the requested class may still be served by another member. A class member with no configured providers, no evaluation capability when evaluating, or a provider/route that cannot serve the request is skipped. Invalid requests, content filtering, and errors without a type do not trigger class fallback by default. Streaming must still report that no output has started before a switch is allowed.

A candidate's own transport retries run before the call moves on. A later candidate whose provider cannot be opened, or whose route facts reject the call, is skipped; on the first candidate these errors fail the call as before. Every candidate is called with its own route `context`, `provider_model`, route `options` under the caller's options, and route facts. Nothing carries over from a previous candidate. A `max_tokens` above the candidate card's `output_tokens` is lowered to that limit and reported in `metadata.adjusted.max_tokens` as `requested` and `sent`; with `strict = true` the candidate rejects the call instead, like any other adjustment. A card without `output_tokens` sets no limit.

A streamed call moves on only while the client has received nothing, which the driver reports as `stream_started = false` in the error details. After the first chunk an error never moves the call on. While nothing has been sent, the framework drivers hold the stream's error chunk back; `llm` sends it if the whole call fails, so a call without fallback streams exactly as before. A driver that does not report `stream_started` never falls back while streaming. Drivers built on `output` use `output.send_or_defer_error` and `output.stream_error_details` for this.

Embeddings move only between the routes of the resolved card, because vectors of different models are not compatible. Evaluation skips fallback models that do not declare the `evaluate` capability. `llm.status` and calls with an explicit `provider_id` do not fall back; `route` together with `provider_id` is rejected, because a direct call bypasses the catalog the pin refers to.

Per-call options, never sent to the driver:

`generate` accepts `prepare_request(context)` to shape a fresh request for each
attempted model or route. The context contains `model` (the resolved card, or
`nil` for a direct provider call), `provider_id`, and `provider_model`. Return
`{ messages = prompt_input, max_tokens = optional_limit }`, or `nil, err`.
Messages use the same input formats as `generate`; build fresh messages and do
not mutate the supplied model card. Preparation runs before output limits and
context admission, so each candidate's limits still apply. Errors use the
existing preflight failure behavior. Without this callback, request construction
is unchanged. The callback runs locally and is never sent to a driver.

```lua
llm.generate(builder, {
    model = "claude",
    fallback = { "gpt-5" },   -- replaces class/card model fallbacks; false also disables other routes
    deadline_ms = 60000       -- budget for the whole call
})

-- Exactly one route and no chain, e.g. to stay on the model that answered an earlier step
llm.generate(builder, { model = "claude", route = earlier_result.metadata.route })
```

`deadline_ms` caps each request timeout to the remaining budget, stops transport retries that would end past it, and does not start a fallback candidate with less than 5 seconds left.

A successful resolved call reports the answering route in `metadata.route` (`model`, `provider_id`, `provider_model`). Earlier failures are listed in `metadata.fallbacks`: `model`, `provider_id`, `provider_model`, then `error_type` and `message`, or `skipped = true` and `message`. Usage is tracked under the model that answered. A failed chain returns the last error message followed by the candidates that were tried.

## Providers

- `wippy.llm.claude` - Anthropic Claude (direct API)
- `wippy.llm.bedrock` - AWS Bedrock (Converse API for text generation, InvokeModel for embeddings)
- `wippy.llm.openai` - OpenAI native via the Responses API (`/v1/responses`) — GPT-5.x, o-series, encrypted reasoning persistence, `xhigh`/`minimal` reasoning effort; also supports typed evaluation via `/v1/decisions`. Use this for `api.openai.com`.
- `wippy.llm.openai_compat` - OpenAI-compatible Chat Completions (`/v1/chat/completions`) — Ollama, vLLM, llama.cpp, LM Studio, OpenRouter, Together, Groq, Fireworks, DeepInfra, Mistral, DeepSeek, etc. Use this for any non-OpenAI backend that exposes a `/chat/completions` endpoint.
- `wippy.llm.google.vertex` - Google Vertex AI
- `wippy.llm.google.generative_ai` - Google Generative AI (Gemini)

### Environment Variables

```
# Claude
ANTHROPIC_API_KEY
ANTHROPIC_API_VERSION       # default: 2023-06-01
ANTHROPIC_BASE_URL          # default: https://api.anthropic.com
ANTHROPIC_TIMEOUT           # default: 240

# OpenAI (Responses API — wippy.llm.openai)
OPENAI_API_KEY
OPENAI_ORGANIZATION
OPENAI_BASE_URL             # default: https://api.openai.com/v1
OPENAI_TIMEOUT              # default: 600

# OpenAI-compatible (Chat Completions — wippy.llm.openai_compat)
OPENAI_COMPAT_API_KEY       # may be unused for local Ollama
OPENAI_COMPAT_BASE_URL      # e.g. http://localhost:11434/v1 for Ollama
OPENAI_COMPAT_ORGANIZATION
OPENAI_COMPAT_TIMEOUT       # default: 600

# AWS Bedrock
AWS_ACCESS_KEY_ID           # optional, for local dev
AWS_SECRET_ACCESS_KEY       # optional, for local dev
AWS_SESSION_TOKEN           # optional, for temporary credentials
AWS_REGION                  # default: us-east-1
BEDROCK_BASE_URL            # override endpoint
BEDROCK_TIMEOUT             # default: 600

# Google
GOOGLE_CREDENTIALS          # service account JSON
GOOGLE_API_KEY              # for Generative AI
```

The two OpenAI providers use independent env vars so you can run real OpenAI (`wippy.llm.openai`) and a local model (`wippy.llm.openai_compat`) side by side without conflicts.

In ECS/EKS pods, AWS credentials are resolved automatically from the container metadata endpoint. No env vars needed in production.

## Contracts

- `wippy.llm:generator` - Text generation with tool calling
- `wippy.llm:embedder` - Embedding generation
- `wippy.llm:evaluator` - Typed probabilistic evaluations
- `wippy.llm:structured_output` - Schema-constrained generation
- `wippy.llm:provider` - Provider health status
- `wippy.llm:usage_tracker` - Token usage tracking

## Subnamespaces

- `wippy.llm.claude` - Claude provider (direct API)
- `wippy.llm.bedrock` - AWS Bedrock provider
- `wippy.llm.openai` - OpenAI native (Responses, embeddings, and Decisions evaluation)
- `wippy.llm.openai_compat` - OpenAI-compatible (Chat Completions) for Ollama / vLLM / OpenRouter / Together / Groq / etc.
- `wippy.llm.google` - Google providers (Vertex AI, Generative AI)
- `wippy.llm.typesafe` - TypeSafe Jev evaluation provider
- `wippy.llm.discovery` - Model and provider discovery
- `wippy.llm.util` - Utilities (text compression)
- `wippy.llm.env` - Environment configuration

### Context admission

Resolved `generate` and `structured_output` calls estimate prompt text and request
structure, including tools or the output schema, before dispatch. Admission uses the selected
model card's `max_tokens` context window and reserves the effective configured
`max_tokens` output budget. An omitted budget retains the provider defaults; the
card's output ceiling does not become a requested budget.
Cards without a context window and direct provider calls retain their existing
behavior. Estimates use the existing four-bytes-per-token approximation; they are
not provider tokenizer counts. Message metadata used by the host and cache marker
identities do not count; reusable thinking blocks remain part of the estimate.
The outgoing messages retain all their fields.

Image/document base64 data and resource URLs are transport, so their byte lengths
are excluded from the text estimate. Native `input_image` and `input_file` transport
fields receive the same treatment. Text document sources and document context
still count. Media token costs vary by provider and model; the current contracts
do not expose a reliable estimate. When media costs are unknown, checkpoint/error
details and rejected-usage metadata include `unestimated_media_parts` so the text
estimate is not mistaken for the complete multimodal cost. Providers continue to
enforce media and total-context limits; their errors remain unchanged.

`generate` accepts an optional `checkpoint` with `token_threshold` and a
`compact(info)` callback. When the estimate crosses that threshold or the context
window, the callback returns a replacement prompt or `nil, error`. The replacement
is checked once before dispatch. Agent steps accept the same optional runtime
option, with a callback that returns a conversation prompt builder; Agent retains
its system instructions, cache markers and recalled memory around that builder.
Checkpoint callbacks require LLM admission support. With an older supported LLM,
ordinary Agent calls keep working; requesting a checkpoint callback returns an
explicit configuration error before provider dispatch.

A prompt that still exceeds the window returns `nil, error, details` with
`details.error_type = llm.ERROR_TYPE.CONTEXT_WINDOW` (`context_window`),
`estimated_prompt_tokens`, `requested_output_tokens`, `context_window` and `model`.
The native error preserves its kind, retryability, message and admission details.
Existing class and configured model routing can select a candidate with a larger
window; admission checks each candidate before dispatch. Checkpoint failures
terminate the call.

Admission and provider rejections use the existing usage tracker. Metadata adds
`outcome = "rejected"`, the estimated prompt size, requested output size and the
error type and finish reason when available. Billable token fields contain only
usage actually reported by the provider (`details.tokens` of a failed reply);
absent usage remains zero. Caller metadata and the optional `context_id` are
preserved. No schema migration is required.
