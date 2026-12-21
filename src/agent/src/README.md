# Agent

LLM agent framework with compilation, tool execution, traits, delegation, and memory recall.

Per-step memory recall is labeled as background context, separate from user
messages and new requests. It supports the current task without replacing it;
the conversation and its tool results remain in their original order.

## Installation

```yaml
- name: dep.wippy.agent
  kind: ns.dependency
  component: wippy/agent
  version: ">=v0.4.0"
```

Requires `wippy/llm >= 0.5.31`.

Tool execution preserves canonical executor errors. A normal result of
`{ success = false, error = "non-empty error text" }` also sets the existing
`ToolExecResult.error` field, while keeping the original result intact. Both
sequential and parallel callers apply this before after-execute wrappers run.
An `error` field alone, or a false `success` without a non-empty string error,
remains ordinary result data.

Errors keep the wrapper outcome `continues` / `tool_execution_failed`: the
model may correct a call. The host owns retry limits and stopping the turn;
the caller adds no retry API or configuration.

## Agent Context

The primary SDK entry point. Chains configuration calls and produces a compiled agent runner.

```lua
local agent_context = require("context")

local ctx = agent_context.new({
    context = { session_id = "abc123", user_id = "u1" },
    delegate_tools = {
        enabled = true,
        description_suffix = " (delegate agent)"
    }
})

local runner, err = ctx
    :add_tools({ "my_ns:search", { id = "my_ns:fetch", alias = "web_fetch" } })
    :add_delegates({
        { id = "specialist_ns:specialist", name = "ask_specialist", rule = "for technical questions" }
    })
    :set_memory_contract({
        implementation_id = "my_ns:memory_impl",
        context = { user_id = "u1" },
        options = { max_items = 5 }
    })
    :load_agent("my_ns:my_agent")
```

### Runtime Switching

```lua
-- Switch to a different agent (recompiles with current tools/delegates)
local ok, err = ctx:switch_to_agent("my_ns:other_agent")

-- Switch model on the current agent
local ok, err = ctx:switch_to_model("claude-opus")

-- Update runtime context
ctx:update_context({ locale = "en-US" })

-- Get current state
local config = ctx:get_config()
-- config.current_agent_id, config.current_model, config.delegate_tools_enabled
```

### Inline Agent Spec

`load_agent` accepts a table instead of an ID string:

```lua
local runner, err = ctx:load_agent({
    id = "inline-agent",
    name = "helper",
    prompt = "You are a concise helper.",
    model = "claude-sonnet",
    max_tokens = 1024,
    tools = { "my_ns:search" }
}, { model = "claude-opus" }) -- model override
```

## Agent Definition (YAML)

Agents are defined as registry entries with type `agent.gen1`:

```yaml
entries:
  - name: my_agent
    kind: registry.entry
    meta:
      type: agent.gen1
      name: my-agent
      title: My Agent
      comment: A helpful assistant
      class: [public]
    prompt: |
      You are a helpful assistant.
    model: claude-sonnet
    max_tokens: 4096
    temperature: 0.7
    thinking_effort: 50
    tools:
      - my_ns:tool_one
      - id: my_ns:tool_two
        alias: custom_name
        context:
          setting: value
      - my_ns:*                    # wildcard: all tools in namespace
    traits:
      - time_aware
      - id: custom_trait
        context:
          key: value
    memory:
      - "Background knowledge item"
    delegates:
      - id: specialist_ns:specialist_agent
        name: ask_specialist
        rule: for complex technical questions
    memory_contract:
      implementation_id: my_ns:memory_impl
      context:
        user_id: ${user_id}
      options:
        max_items: 5
        max_length: 2000
        recall_cooldown: 2
        min_conversation_length: 3
```

## Compilation

The compiler resolves tools, traits, and delegates from a raw agent spec into a runnable `CompiledAgentSpec`.

```lua
local compiler = require("compiler")
local agent = require("agent")

local compiled_spec, err = compiler.compile(raw_spec, {
    context_merger = function(trait_ctx, agent_ctx, tool_ctx)
        -- custom 3-way merge
        local merged = {}
        for k, v in pairs(trait_ctx or {}) do merged[k] = v end
        for k, v in pairs(agent_ctx or {}) do merged[k] = v end
        for k, v in pairs(tool_ctx or {}) do merged[k] = v end
        return merged
    end,
    delegates = {
        generate_tool_schemas = true,
        description_suffix = " (delegate agent)",
        tool_schema = {
            type = "object",
            properties = {
                message = { type = "string", description = "The message to forward" }
            },
            required = { "message" }
        }
    }
})

local runner, err = agent.new(compiled_spec)
```

### Compiled Spec Structure

```lua
{
    id = "my_ns:my_agent",
    name = "my-agent",
    description = "A helpful assistant",
    model = "claude-sonnet",
    max_tokens = 4096,
    temperature = 0.7,
    thinking_effort = 50,
    prompt = "Combined system prompt with trait prompts appended",
    tools = {                       -- keyed by canonical name
        tool_one = {
            name = "tool_one",
            description = "...",
            schema = { ... },
            registry_id = "my_ns:tool_one",
            context = { agent_id = "my_ns:my_agent" },
            meta = {}
        },
        ask_specialist = {          -- delegate tool
            name = "ask_specialist",
            description = "Forward the request to for complex technical questions",
            schema = { ... },
            agent_id = "specialist_ns:specialist_agent",
            context = { ... }
        }
    },
    memory = { "Background knowledge item" },
    memory_contract = { ... },
    prompt_funcs = {                -- from traits with prompt_func_id
        { trait_id = "...", func_id = "...", context = { ... } }
    },
    step_funcs = {                  -- from traits with step_func_id
        { trait_id = "...", func_id = "...", context = { ... } }
    }
}
```

## Running Steps

```lua
local prompt = require("prompt")

local builder = prompt.new()
    :add_user("What's the weather in Tokyo?")

local response, err = runner:step(builder, {
    context_id = "abc123",
    context = { session_id = "abc123" },
    stream_target = { reply_to = process.self(), topic = "stream" },
    tool_call = "auto",
    disable_memory_recall = false,
    drop_stale_thinking = true,    -- strip blocks bound to another prefix before the request
    thinking_is_current = nil,     -- optional function(msg, fingerprint) -> boolean
    previous_memory_ids = { "mem_1", "mem_2" },
    stop_check = function() return stop_requested end,
    cancel = turn_cancel,
    cache_ttl = "1h",              -- optional: replaces agent_options.prompt_cache.ttl for this step
    guardrail = { identifier = "gr7wblcxdk6sht", version = "1" },  -- optional: llm guardrail for this step
    route = earlier_response.route_pin  -- later steps of a turn: stay on the model that answered
})
```

`guardrail` is the `guardrail` option of `llm.generate` (see the LLM README, Bedrock guardrails).
It evaluates the user message the host marks with `metadata.guard_content = true`, typically the
end user's message of the current turn, on every step of that turn; a step without it leaves the
guardrail to the model route. With a `wippy/llm` that predates guardrails, a step that sets
`guardrail` fails with `invalid_request` before the model call.

`context_id` is optional and passes through to LLM usage tracking. It identifies the
conversation independently of the agent's prompt and tool execution `context`.

`stop_check` runs after prompt functions and memory recall, immediately before
provider generation. When it returns true, `step` returns `{ stopped = true }`
without a provider request; that result carries no `prefix_fingerprint` and no
`context_notes`, since nothing was sent.

A prompt function that fails fails the step with an error naming the function,
keeping its error kind and retryability; the request is not sent without its text.

`cancel` is a channel the host closes to cancel the in-flight provider call (see
`llm.generate`). The step then returns `{ stopped = true, result = <text streamed
before cancellation>, finish_reason = "cancelled" }`. The same channel passed as
the third argument of `tool_caller:execute(context, validated_tools, cancel)`
cancels pending tool calls; completed peers keep their results.

### Route Pinning

When the model's first route fails and `llm` answers from a fallback model, the rest of the turn has to stay on that model: the vendor that produced a tool call must receive its result. Each response carries `route_pin`: the route the host passed in, or the route that answered when this step fell back, otherwise `nil`. A host that drives a multi-step turn passes `route_pin` back as `route` in the runtime options of the next step and drops it when a new turn starts. While the first route answers nothing is pinned, so every step keeps its fallback chain. An agent runner lives for one step or one run, so the host keeps the pin, not the runner.

### Response Structure

```lua
{
    result = { ... },               -- content blocks from LLM
    tool_calls = {                  -- nil if none
        {
            id = "call-123",
            name = "get_weather",
            arguments = { location = "Tokyo" },
            registry_id = "my_ns:get_weather",
            context = { agent_id = "..." }
        }
    },
    delegate_calls = {              -- nil if none
        {
            id = "call-456",
            name = "ask_specialist",
            arguments = { message = "..." },
            agent_id = "specialist_ns:specialist_agent",
            context = { from_agent_id = "...", to_agent_id = "..." }
        }
    },
    tokens = { prompt_tokens = 100, completion_tokens = 50, thinking_tokens = 0 },
    finish_reason = "stop",
    route_pin = { model = "...", provider_id = "...", provider_model = "..." },  -- nil until a step fell back
    memory_recall = { memory_ids = { "mem_3" }, count = 1 },
    context_notes = { ... },        -- positional notes sent after the conversation; nil if none
    prefix_fingerprint = "9f2c...", -- sha256 of the sent system text and tools
    memory_recall_error = nil       -- string when a configured recall failed
}
```

### Context notes

A step can send notes after the conversation, such as recalled memory. Each
note is a developer message with `metadata.preserve_position = true` and is
returned in `context_notes`. The host persists the notes, in order, after the
messages it passed to the step and before the step output (assistant text or
function calls). The next step then replays them at the position they were sent,
so the provider prefix, the prompt cache and earlier thinking blocks stay valid.
When the host discards the step output, it discards the notes with it.

Lifecycle notes the host builds per step (before_step, activation messages) follow
the same rule: persist each one as a positional note where it was sent. A per-step
note that is sent once and then dropped or rebuilt changes the prefix before the
output it produced; that restarts the prompt cache and invalidates every later
thinking block, not only the cache.

Memory recall runs whenever the agent has a memory contract and recall is not
disabled; its note is a context note. A host that does not persist the notes
sends each note once and drops it from the next request, which edits the history
before the output it produced. The recall cooldown reads `metadata.memory_ids`
from the persisted notes.

### Prefix fingerprint

`prefix_fingerprint` is a sha256 over the system text and tools as drivers send
them: the compiled system prompt together with ordinary (non-positional) system
messages in the conversation, which Claude and Bedrock hoist into the top-level
system, without blank text, and each tool's name, description, schema and native
definition (a `meta.claude` that names a `type`). Registry ids and other registry
metadata (comment, tags, title, a `meta.claude` without a `type`) do not reach the
provider and are not part of it. It is stable across steps while
the sent system text and tools stay the same. It describes the request actually sent:
when a checkpoint callback replaces the history, the fingerprint is recomputed
from the replacement, and stale thinking in the replacement is judged against it.

The projection is the Claude and Bedrock prefix. Other drivers bind a different
one: OpenAI moves developer messages into `instructions`, and Google filters tool
schemas, so equal fingerprints there are necessary but not sufficient for an
identical prefix.

The model is not part of the fingerprint. A host switching providers should
use `thinking_is_current` to check provenance when reasoning replay is enabled.
The fingerprint alone cannot establish that a destination accepts the old reasoning. The fingerprint covers only the system and tools
prefix; edits to earlier messages are not detected by it.

### Stale thinking

The fingerprint is computed before the request, so the agent strips stale
thinking blocks itself:

1. The host stores `response.prefix_fingerprint` as `metadata.prefix_fingerprint`
   on every assistant or function call row carrying replayable reasoning. This
   includes `thinking_blocks`, `reasoning_details` and plaintext `thinking`.
   Rows without a matching fingerprint are stale by default. The host stores
   `response.metadata.content_positions` on the same row when present, which keeps
   a response that interleaves thinking, text and calls in its order on replay.
2. On later steps the host passes `drop_stale_thinking = true`. Before the
   request, the agent removes the blocks of every message up to and including the
   last one whose `metadata.prefix_fingerprint` differs from the current
   fingerprint; a message with blocks and no stored fingerprint counts as stale.
3. A host with its own epoch (a checkpoint id, a compaction boundary) passes
   `thinking_is_current = function(msg, fingerprint) ... end`, which replaces the
   default comparison.

The current tool round (the last assistant turn, while only its tool results,
notes and user messages joining the tool-result turn follow it) keeps its blocks
even when they are stale: the provider requires the final assistant turn of a
tool round to keep its thinking, so those blocks are left to the provider's
drop-on-mismatch handling, and only earlier turns are stripped. The agent marks
them `metadata.stale_thinking` on the copies it sends: when the route's final
thinking object cannot carry a binding (`thinking_effort` 0 on a route not declared
`always`, a `none` route, `between_tools`), Claude and Bedrock leave them out of the
request instead of sending them unbound, which an enforcing model rejects on every
retry. User content
(a user message, a developer message or a positional system note) after an
assistant turn with no tool result in between ends that turn; ordinary system
messages, which drivers hoist into the top-level system, do not.

A truncated step (`truncation_reason = "tool_calls"`) discards its calls, so its
`metadata` drops them from `content_positions` along with the thinking that led to
them. Rows persisted from it replay as a turn that ends in text, or as nothing.

Stripping works on copies: the host's message tables keep their blocks, and the
stored fingerprint never reaches the provider. When a stale turn still has a
function call without a result, the step fails with that error and sends no
request. The same stripping applies to a checkpoint replacement history.

The Claude API can drop mismatched blocks itself
(`thinking.block_binding.prefix_mismatch_behavior = "drop_block"`). That covers
what the host cannot know, such as an edit to an earlier message; stripping by
fingerprint keeps known-stale blocks out of the request so they are not dropped,
re-billed and reported on every request.

A configured recall that fails (the provider errors, cannot be opened, or
returns no valid `memories` list) does not stop the step: generation runs
without recalled memory and `memory_recall_error` describes the failure. It is
kept on truncated, cancelled and stopped results; when generation fails,
`step` returns `{ memory_recall_error = ... }` together with the generation
error. Skipped recall and an empty `memories` list are not errors.

### Prompt caching

The runner marks two cache breakpoints: after the system prompt and after the
newest user or tool-result message. Trailing developer messages and positional
notes in the builder (lifecycle messages, turn context) and the memory recall
are placed after the conversation breakpoint, so the next step reuses the cached
prefix.

Prompt function output is part of the system prompt. Prompt functions must
return the same text on every step of a conversation: anything that changes per
step or per turn (the current time, recalled facts, status) changes the prefix
before every earlier message. Put such context in positional notes the host
persists instead (see Turn context).

`agent_options.prompt_cache.ttl` sets the cache lifetime the runner asks for on
every step, as the `cache_ttl` option of `llm.generate`. A trait can set it for
every agent that carries the trait, and the agent's own `agent_options`
override the trait. A `prompt_cache` that is not a table, or a `ttl` that is not
a non-empty string, fails compilation; the model driver checks the value itself
(Claude accepts `"5m"` and `"1h"`). A host replaces it for one step with
`cache_ttl` in the runtime options. With neither, the model route decides.
Set the lifetime from the first step of a conversation: a step that switches to
`"1h"` writes only its new tail for an hour, while the prefix cached by earlier
steps keeps its five-minute lifetime.

```yaml
  - name: long_waits
    kind: registry.entry
    meta:
      type: agent.trait
      name: Long waits
      comment: Keeps the prompt cache across long tool calls and user pauses
    agent_options:
      prompt_cache:
        ttl: 1h
```

### Loaded traits

A host can change the trait list during a conversation (`agent_context:set_active_traits`). By default the new traits join the system prompt and the tool list like any other trait. That changes the request prefix: the prompt cache restarts and earlier thinking blocks are dropped.

`agent_options.trait_loading = "append"` renders a trait where it was loaded instead:

- The system prompt holds the agent's prompt and the traits that were not loaded during the visible history. The compiled text of a loaded trait is sent as a positional note after all calls and results of the assistant turn that loaded it. Per-step prompt functions continue to render in the current system prompt so later context changes update its fingerprint and preserve the earlier note.
- The function result that loaded the trait names the trait's tools in `metadata.tool_additions`, and every request carries `expect_tool_additions = true`. `options.tools` stays the full list. A model route that declares `deferred_tools` keeps the request prefix unchanged when the tools appear (see Tool Additions in the LLM module); other routes send the full list as before.
- `prefix_fingerprint` covers the system prompt and the tools without the loaded traits, so loading a trait with stable system text keeps earlier thinking blocks on a route that declares `deferred_tools`. On other routes the driver treats thinking that predates the loaded tools as stale.

The runner learns what was loaded from the conversation. The host stores `loaded_traits = { agent = <agent id>, keys = { ... } }` in the metadata of the function result whose control added the traits, and passes it on when it rebuilds the prompt:

```lua
builder:add_function_result(name, content, call_id, {
    metadata = { loaded_traits = { agent = runner.id, keys = added_keys } }
})
```

`keys` are the trait keys that were not compiled before the change: `runner.trait_keys` lists the compiled keys, and `agent_context:trait_keys(list)` gives the keys of a trait list without compiling it. A key is the trait id, followed by a hash of the attachment context when the attachment has one.

A trait counts as loaded only while the result that announced it is part of the history the host sends, and only when the announcement names this agent. Once a checkpoint drops that result, the trait returns to the system prompt and the ordinary tool list in the same request. When the same key is announced twice, the later result wins. Removing a loaded trait changes the message that announced it, so the prefix changes from that point on.

A tool is named in `tool_additions` only when every trait that brings it was loaded. A tool the agent declares itself, or one that another trait also brings, stays in the ordinary tool list, so loading a trait never moves a tool the model already had. A tool that several loaded traits bring is named where the first of them was loaded. The compiled spec lists the traits behind each tool in `tools[name].traits`; the field is absent when the agent declares the tool itself.

`trait_loading` accepts `"append"` and `"rebuild"` (the default); any other value fails compilation. A trait can set it for every agent that carries the trait.

### Turn context

`agent_options.turn_context` declares per-turn context the host adds to each
user turn. The `time_aware` trait sets
`turn_context.time = { timezone = <context.timezone>, format = <context.time_format> }`.
The layout key is `time_format` because the trait context is merged with the
agent context, where a generic `format` key belongs to other features;
`timezone` keeps its existing meaning.
When a user message arrives, the host renders the note once and persists it as a
positional note right after that message:

```lua
local turn_context = require("turn_context")  -- wippy.agent:turn_context

local note, err = turn_context.render(runner.agent_options, time.now())
-- "The current date and time is Tuesday, November 3, 2026 at 09:41 UTC."
if note then
    builder:add_system(note, { preserve_position = true })
end
```

The note ends with "Use this temporal context when relevant to your responses."
`render` returns nil when the agent declares no time context, and an error for an
empty or unknown timezone or a `format` that is not a non-empty string. `format`
is an optional Go time layout for the date and time part. The note carries the
exact minute and is never rebuilt; the framework does not inject it per step.
The legacy `time_interval` setting is ignored, so existing configurations still
compile. A malformed `time_format` still fails compilation.

### Token Tracking

```lua
local stats = runner:get_stats()
-- stats.total_tokens.prompt
-- stats.total_tokens.completion
-- stats.total_tokens.thinking
-- stats.total_tokens.total
```

## Tool Execution

```lua
local tool_caller = require("caller")

local caller = tool_caller.new()
    :set_strategy(tool_caller.STRATEGY.PARALLEL) -- or SEQUENTIAL (default)

-- Validate tool calls from LLM response
local validated, err = caller:validate(response.tool_calls)

-- Execute tools with session context
local results = caller:execute({ session_id = "abc123" }, validated)

for call_id, result in pairs(results) do
    if result.error then
        builder:add_function_result(result.tool_call.name, json.encode({ error = result.error }), call_id)
    else
        builder:add_function_result(result.tool_call.name, json.encode(result.result), call_id)
    end
end
```

### Result Listener

A host that persists each tool result as soon as its call finishes registers a
listener. It receives the call ID and that call's final result, the same table
the batch returns under that ID:

```lua
caller:set_result_listener(function(call_id, result)
    local _, err = store:save_observation(call_id, result)
    if err then return nil, err end
end)

local results, err = caller:execute(context, validated, cancel)
if err then
    -- the listener failed; calls whose results it did not accept run again on recovery
end
```

- Each call ID is delivered exactly once, including invalid calls, argument
  parse failures, start failures, tool errors and cancelled calls. Explicit
  failure payloads (`success = false` with an `error` string) are already
  reflected in `result.error`.
- Sequential execution delivers each result before the next call starts.
  Parallel execution delivers results in completion order, so a fast call is
  delivered while slower peers are still running. Calls that fail before they
  start are delivered as soon as the failure is known.
- Delivery happens before `after_execute` wrappers run; the wrappers and the
  return value still receive the complete batch keyed by call ID.
- The listener runs synchronously. Stop is observed only after a listener in
  progress returns, so keep listeners short.
- A listener fails by raising or by returning a non-nil second value. The batch
  then stops: no further call starts, calls still running are cancelled, results
  of calls that finished but were not yet delivered are dropped without
  cancelling them, `after_execute` wrappers do not run, and `execute` returns
  `nil` and an error naming the call ID whose delivery failed. Every result
  delivered before that call was accepted by the listener.
- The listener must not mutate the result; it is the table the batch returns.
- `set_result_listener(nil)` removes the listener.

### Precomputed Results

A host can settle some calls of a batch itself, for example when a person
denies a tool call or stops the batch before it runs. It passes those results
to `execute`, and those calls do not run:

```lua
if tool_caller.FEATURES and tool_caller.FEATURES.precomputed_results then
    results, err = caller:execute(context, validated, cancel, {
        precomputed_results = {
            [denied_call_id] = { error = "Tool call was denied" },
        },
    })
end
```

- `tool_caller.FEATURES.precomputed_results` is `1` when the caller supports
  the option. Check it before passing the option.
- Without the option, or with an empty `precomputed_results` table, `execute`
  works exactly as before.
- `execute` checks the option before it does anything else. Every key must be a
  call ID in `validated`, and every value must be a table. Otherwise `execute`
  returns `nil` and an error such as
  `Precomputed result for unknown tool call ID: <id>`. No call starts, the
  listener is not called, and no wrapper runs.
- Each precomputed result is copied. The copy gets `tool_call = validated[id]`
  when the result has no `tool_call`, and it is normalized like a real result,
  so an explicit failure payload sets `error`. The caller's tables, including
  `validated`, are not changed.
- Precomputed results reach the result listener before any call starts, in
  model order (the order of `get_last_tool_calls()`), then any other IDs sorted
  by ID. If the listener fails on one of them, no call starts, `after_execute`
  wrappers do not run, and `execute` returns `nil` and the error.
- The other calls run as usual, with the same strategy and cancellation checks.
  Cancellation marks unstarted and unfinished real calls as cancelled. Real
  calls that already finished keep their results, invalid calls keep their
  validation errors, and precomputed results are never replaced or marked as
  cancelled.
- Results for precomputed IDs reach the listener and `after_execute` wrappers
  like real results. Each call ID is delivered exactly once, wrappers get
  `tool_calls` unchanged and the complete `tool_results`, and the return value
  holds both real and precomputed results.

### Approval guard

A host that asks a person before some tools run (`meta.approval`) can't ask
inside the work a call starts: a delegated agent, a workflow, a code run. It
sets the context key `tool_approval_guard` (a table) on the calls it releases.
Whatever those calls start inherits the context, and there a tool that asks for
approval is refused; every other tool runs.

- `tool_caller:execute` checks each call. A refused call has no result and a
  typed error: kind `PERMISSION_DENIED`, `details.code`
  `tool_approval_required`, or `tool_approval_unchecked` when the tool's
  registry entry can't be read, with the kind of the read error in
  `details.cause`.
- The host itself calls `tool_caller:set_approval_decided(true)` on the caller
  that runs the calls it has decided. `tool_caller.FEATURES.approval_guard` is
  `1` when the caller supports this.
- The key counts as set whatever its value. A module that merges contexts or
  stores them for a later process must keep it.
- A module that calls registry functions without the tool caller asks
  `wippy.agent:approval_guard` first:

```lua
local refused = approval_guard.ask(context, function_id, args)
if refused then return nil, refused end
```

Without the key, `ask` reads nothing and returns nil. With it, the private
function `wippy.agent:approval_check` reads the called entry with a right of its
own, so the caller needs no `registry.get` on it. The host must allow its users
`funcs.call` on `wippy.agent:approval_check`; without it every guarded call that
asks this way is refused with `tool_approval_unchecked`.

### Exclusive Tools

Tools with `meta.exclusive = true` in their registry entry cancel all other concurrent tool calls in the same batch. Only one exclusive tool is allowed per batch.

### Approval declaration

A tool asks for the person's approval through `meta.approval`. The agent
framework does not enforce it; a host such as `wippy/session` does, and reads
it with `wippy.agent:approval_meta`, so every host applies the same rule.

```yaml
meta:
  title: Send mail
  approval:
    required: true
    summary: "Send mail to {to}: {subject}"
    note: "Mail leaves the workspace and cannot be recalled."
```

An action tool that mixes harmless and destructive actions behind one argument
asks only for the listed actions:

```yaml
meta:
  input_schema:
    type: object
    properties:
      action: { type: string, enum: [list_issues, create_issue, delete_issue] }
  approval:
    required: true
    when: { action: [delete_issue] }
    title:
      delete_issue: "Delete issue"
    summary:
      delete_issue: "Delete issue {id:name}"
    note:
      delete_issue: "Deleting cannot be undone."
    names: app.issues:approval_names
```

- `required`: `true` marks the tool. The short forms `approval: required` and
  `approval: true` do the same; `approval: tool_asks_user` means the tool asks
  through its own interface.
- `approve_all`: `false` keeps every call asked even after Approve all.
- `title`: what the card asks for, in place of the tool's title.
- `summary`: the card's sentence. `{name}` is a top-level argument, `{a.b}` and
  `{items.0}` walk objects and arrays, `{{` and `}}` are literal braces.
  `{id:name}` shows the name of the object the argument refers to.
- `note`: a short reason shown with the card.
- With `when`, `title`, `summary` and `note` may each be a map from a listed
  value to its text.
- `names`: the id of a function that names the objects the arguments refer to.
  A host calls it with `{ registry_id, args }` as the person who is asked; it
  answers a map from argument path to name, for example
  `{ id = "Login fails on Safari" }`, and leaves out what it can't name; the
  sentence then shows the argument and says that its name is not available. A
  name is only shown. It takes no part in the decision or in the call.
- `when`: one argument whose input schema declares an `enum`, and values from
  it. A call asks when the argument is a listed value or anything other than
  an exact member of the enum (missing, another type, other case, padded). A
  `when` the schema does not back asks for every call. Keep `required: true`
  beside `when`: hosts that predate `when` then ask for every action.

`approval_meta.read(meta)` never fails: a malformed declaration asks (fails
closed) and its warnings are returned for the host to log.
`approval_meta.asks(meta, args, input_schema)` answers whether one call asks
(the schema may be a table or JSON text). `approval_meta.title_for(read, args)`,
`approval_meta.summary_for(read, args)` and `approval_meta.note_for(read, args)`
give the author's title, sentence template and note for one call; for a tool
with `when` they answer only for a listed action, so any other call keeps the
tool's title, the automatic line and the registry description.

## Traits

Traits add reusable capabilities (prompt text, tools, delegates) to agents at compile time.

### Trait Definition (YAML)

```yaml
entries:
  - name: time_aware
    kind: registry.entry
    meta:
      name: Time Aware
      type: agent.trait
      comment: Adds current time context
    build_func_id: wippy.agent.traits:init_time_aware
    prompt_func_id: my_ns:time_prompt_func   # called at each step
    step_func_id: my_ns:time_step_func       # called at each step
    tools:
      - my_ns:get_current_time
      - id: my_ns:calendar
        alias: cal
        context:
          timezone: UTC
    context:
      timezone: UTC
```

### Trait behaviors and compatibility

Put related lifecycle, checkpoint, and tool behavior under `behaviors` in a
trait registry entry. `handles` selects phases; a handler binding runs only for
the selected phases. A checkpoint configuration without a checkpoint handler
still contributes the supported agent checkpoint options.

```yaml
entries:
  - name: durable_memory
    kind: registry.entry
    meta:
      type: agent.trait
      name: Durable Memory
    behaviors:
      memory:
        kind: memory
        handles: [recall, activate, before_step, checkpoint, deactivate]
        handlers:
          recall: my_ns:memory_impl
          lifecycle: my_ns:memory_lifecycle
          checkpoint: my_ns:memory_checkpoint
        options:
          namespace: project
        recall:
          max_items: 5
        checkpoint:
          token_threshold: 12000
```

Behavior maps compile in key order; arrays compile in declaration order. Within
one trait, behavior-generated bindings and wrappers precede legacy `bindings`
and `tool_wrappers` at equal priority. Both forms may be used together and
remain separate entries. Options for a behavior merge in this order: trait
options, behavior options, attachment options, then phase options. Legacy
lifecycle and tool-wrapper binding option precedence remains unchanged.

`agent_options.thinking_effort` (0-100) overrides the definition's `thinking_effort`. A trait can
set it in its own `agent_options`, so the effort follows the work the trait brings: a drafting trait
may run at low effort on an agent whose default is medium. As with every agent option, the agent's
own `agent_options` win over a trait's. A value outside 0-100, or not a number, is ignored.
An explicit `0` is forwarded to override the route's thinking effort; an unset effort inherits
the route default. The provider and model determine how zero maps to their supported thinking modes.

Checkpoint scheduling uses trait defaults, then explicit `agent_options.checkpoint`,
then session/node checkpoint overrides. Maps merge recursively; lists replace
(an empty list clears); `false`, zero, and empty strings are explicit overrides.
Absent configuration does not enable checkpointing. The same detached effective
options reach the checkpoint binding and function fallback, above binding defaults.
A strict binding failure stops processing without trying the function fallback.
Each binding attempt receives its own option copy.

**Per-agent compaction**

Attach a trait with these fields to configure the default checkpoint summarizer:

```yaml
behaviors:
  compaction:
    handles: [checkpoint]
    checkpoint:
      token_threshold: 12000
      model: class:fast
      temperature: 0.2
      max_tokens: 3000
```

`model`, `temperature`, the session limits (`max_tool_result_chars`,
`max_conversation_chars`, `max_tool_results`, `max_tool_results_chars`), and
dataflow's `max_row_chars` are promoted into `agent_options.checkpoint` only
from behaviors without a checkpoint handler, configuring the default summarizer.
Behaviors with a checkpoint handler keep these keys binding-local. The six
existing keys (`enabled`, `function_id`, `max_memory_chars`, `max_tokens`,
`strict`, `token_threshold`) are promoted with or without a handler; dataflow
also reads `max_memory_chars`.

Explicit `agent_options.checkpoint` overrides these promoted trait defaults.
Effective agent options still override binding-local options at runtime, so a
no-handler behavior's `model` overrides a binding's local `model` when both are
set. Unrelated behavior checkpoint keys stay out of `agent_options.checkpoint`.

Tool wrappers may adjust arguments, redirect a tool, or reorder calls, but must
preserve every original tool-call ID exactly once. Dropping, duplicating, adding,
or replacing an ID fails validation before tools execute, regardless of wrapper
strictness: providers require matching results for every original call.

`wippy.agent:memory.recall` remains the automatic recall contract. Explicit
`handles: [recall]` and `handlers.recall` select its provider; naming a behavior
`memory` alone does not. The provider receives detached attachment context and
effective recall options. An explicit agent `memory_contract` takes precedence
(an empty map disables provider selection); ambiguous trait providers fail
compilation. `recall.enabled = false` disables automatic recall.

Checkpointing reduces the active conversation. The memory provider still owns
durable storage, aging, retrieval, and authorization; there is no built-in
long-term memory store. Host identity refs are not authorization grants.

Behavior lifecycle handlers in `before_step`/`after_step` and tool wrappers in
`after_execute` can return `_control`. The supported declarative subset is
`config` (agent/model/traits/tools), `context` (session/public_meta set/delete,
public_meta clear), and `memory.compact` (boolean). Hosts reuse their canonical
control handlers and apply proposals only after the round's outcomes settle.
`after_step` itself is before tools execute; `after_execute` is before host
persistence. Returned `context` without `_control` is not a host configuration
change. Legacy bindings do not acquire behavior controls implicitly.

`after_persist` runs after the host commits the step's assistant/action record.
`refs.event_id` is that record's `run_context` history id, so
`get_history({ selector = { mode = "range", to_id = refs.event_id } })` includes
it. The phase may precede tool execution, ignores returned messages and
`_control`, and reaches only bindings that select it (`handles: [after_persist]`
or an explicit legacy `phases` entry); bindings without a phase list keep the
four original phases. Delivery is synchronous with no exactly-once guarantee.
Hosts call `lifecycle_runtime.subscribed(bindings, "after_persist")` to make
the extra work of acknowledged persistence conditional on a subscriber.

Hosts explicitly collect these proposals from the lifecycle summary (`controls`)
and from `caller:get_wrapper_controls()`. A host that persists proposals with
the round and replays them after recovery
gives at-least-once delivery, not exactly-once external writes; providers must
make writes and lifecycle hooks idempotent using stable host refs.
`memory.compact = true` requests checkpointing without a token threshold, but
does not bypass an explicit disable or supply a missing provider. False does
not cancel an earlier request. There are no automatic evaluator calls, new
loop thresholds, or built-in steering policies for existing apps.
Critical durable writes must not depend on `deactivate`, which cannot run after
a hard kill; providers need stable persisted IDs and idempotent writes.

The compiler retains the public `bindings` and `tool_wrappers` plans. To catch
misspelled phases or missing lifecycle/tool handlers while authoring, call
`compiler.validate_behaviors(trait.behaviors)`; it returns an array of
`{path, code, message}` diagnostics. Compilation remains permissive for
existing registry entries.

Hosts can use `wippy.agent:lifecycle_controller` to keep transition state in
their own table. `activate(state, {id, model, agent, variant}, opts)` dispatches
`deactivate` for the old agent before `activate` for the new one; `deactivate`
handles host finish. The host supplies `opts.payload(phase, descriptor)` and
`opts.dispatch(agent, phase, payload)`, so it retains reason, refs, checkpoint
scheduling, and tool policy. A successful same-ID/model refresh emits no phases.
An optional `variant` (for example, the effective trait overlay) is copied and
compared by value: changing it causes a transition even at the same ID/model.
Without a variant, existing same-ID/model behavior is preserved. A failed
deactivation keeps the old state; a failed activation leaves it inactive.
A missing stored agent object requires a fallback with matching ID, model,
revision, and trait variant. An unavailable or mismatched fallback fails without
dispatching against a different agent or silently discarding the active state.

### Trait Functions

```lua
-- Build function: called during compilation, returns contributions
local function execute(base_prompt, context)
    return {
        prompt = "Additional prompt text...",
        tools = { { id = "my_ns:dynamic_tool" } },
        delegates = { { id = "other_ns:agent", name = "helper" } },
        context = { extra_key = "value" },
        agent_options = { turn_context = { time = { timezone = "UTC" } } }
    }
end
return { execute = execute }
```

```lua
-- Prompt function: called at each agent:step(); must return the same text on every step
local function execute(base_prompt)
    return "Workspace: " .. ctx.get("workspace_name")
end
return { execute = execute }
```

### Built-in Traits

- `wippy.agent.traits:time_aware` -- Declares `agent_options.turn_context.time` through `build_func_id`; the host renders the note with `wippy.agent:turn_context`. Configurable via context: `timezone` (default UTC), `time_format` (optional Go time layout). It contributes no prompt text; a legacy `time_interval` setting is ignored.

A trait build function that returns an error fails `compiler.compile` with an
error naming the trait and the function.

## Delegation

Delegates are other agents exposed as tools. The LLM calls them like regular tools; the runner separates them in the response.

```lua
-- In agent YAML definition
delegates:
  - id: specialist_ns:specialist_agent
    name: ask_specialist
    rule: for complex technical questions
    context:
      domain: backend
```

```lua
-- After runner:step()
if response.delegate_calls then
    for _, dc in ipairs(response.delegate_calls) do
        -- dc.agent_id:  "specialist_ns:specialist_agent"
        -- dc.name:      "ask_specialist"
        -- dc.arguments: { message = "..." }
        -- dc.context:   { from_agent_id = "...", to_agent_id = "...", domain = "backend" }
    end
end
```

## Memory

### Static Memory

Appended to the system prompt at agent creation:

```yaml
memory:
  - "You specialize in backend systems"
  - "Always cite sources"
```

### Memory Contract (Dynamic Recall)

Configured per-agent, backed by an implementation of the `wippy.agent:memory` contract:

```yaml
memory_contract:
  implementation_id: my_ns:memory_impl
  context:
    user_id: ${user_id}
  options:
    max_items: 3
    max_length: 1000
    recall_cooldown: 1
    min_conversation_length: 2
    enabled: true
```

At each step the runner checks recall eligibility (cooldown, min conversation length), calls `recall` on the memory contract with recent actions and previous memory IDs, and injects matching memories as a developer message.

## Discovery

### Agent Registry

```lua
local agent_registry = require("agent_registry")

local spec, err = agent_registry.get_by_id("my_ns:my_agent")
local spec, err = agent_registry.get_by_name("my-agent")
local agents, err = agent_registry.list_by_class("public")
local agents, err = agent_registry.list_by_class("public", { raw_entries = true })
```

### Tool Resolver

```lua
local tools = require("tools")

local schema, err = tools.get_tool_schema("my_ns:search")
-- schema: { id, registry_id, name, title, description, schema, meta }

local schemas, errors = tools.get_tool_schemas({ "my_ns:search", "my_ns:fetch" })
local ordered, errors = tools.get_tool_schemas_ordered({ "my_ns:search", "my_ns:fetch" })
local found, err = tools.find_tools({ namespace = "my_ns" })
local tool_id, err = tools.resolve_name_to_id("search", { "my_ns:search", "my_ns:fetch" })
local meta_map, errors = tools.get_tools_meta({ "my_ns:search" })
```

### Trait Resolver

```lua
local traits = require("traits")

local trait, err = traits.get_by_id("wippy.agent.traits:time_aware")
local trait, err = traits.get_by_name("Time Aware")
local all_traits = traits.get_all()

-- TraitSpec: { id, name, description, prompt, tools, build_func_id, prompt_func_id, step_func_id, context }
```

### Agent Selector

LLM-powered selection of an agent from a class based on user prompt:

```lua
local selector = require("selector")

local result, err = selector.select_agent("Help me analyze this data", "public")
-- result: { success = true, agent = "my_ns:data_analyst", reason = "..." }

-- Alternative interface
local result, err = selector.execute({
    user_prompt = "Help me analyze this data",
    class_name = "public"
})
```

## Contracts

### `wippy.agent:memory`

Memory recall interface. Implementations provide a `recall` method:

```lua
-- recall input
{
    recent_actions = { "user: How do I optimize?", "tool: analyze_schema -> 3 missing indexes" },
    previous_memories = { "mem_1", "mem_2" },
    constraints = { max_items = 3, max_length = 1000 }
}

-- recall output
{
    memories = {
        { id = "mem_3", content = "User prefers PostgreSQL" },
        { id = "mem_4", content = "Production DB has 50 tables" }
    }
}
```

### `wippy.agent:resolver`

Agent resolution contract. Applications provide a binding to handle custom agent ID formats (e.g., `skill:uuid`). If no binding exists, `context.lua` falls back to registry lookup. The contract has a single `resolve` method:

```lua
-- resolve input
{ agent_id = "skill:abc-123" }

-- resolve output: a raw agent spec table for compilation
{
    id = "skill:abc-123",
    name = "my-skill",
    prompt = "...",
    model = "claude-sonnet",
    tools = { "my_ns:tool" }
}
```

## Subnamespaces

| Namespace | Module | Description |
|---|---|---|
| `wippy.agent` | `agent` | Agent runner |
| `wippy.agent` | `context` | Agent context manager |
| `wippy.agent.compiler` | `compiler` | Agent compilation |
| `wippy.agent.discovery` | `registry` | Agent registry lookup |
| `wippy.agent.discovery` | `tools` | Tool schema resolver |
| `wippy.agent.discovery` | `traits` | Trait resolver |
| `wippy.agent.discovery` | `selector` | LLM-powered agent selector |
| `wippy.agent.tools` | `caller` | Tool execution (sequential/parallel) |
| `wippy.agent.traits` | `time_aware` | Built-in time-aware trait |
| `wippy.agent` | `canonical` | Order-independent JSON for hashes and deduplication keys |

`wippy.agent:canonical` writes a value as JSON with object keys in byte order, so
equal values give equal text. Different values never give equal text, except
values the runtime JSON decoder or encoder already make equal (see the end of
this section). The prefix fingerprint and the Attention read deduplication keys
use it. An array is written up to its largest index, and a missing item (the JSON
decoder leaves one for `null`) is written as `null`. An empty table keeps the
runtime JSON encoder's choice of `{}` or `[]`. The encoder uses its own
stack, so any nesting the runtime decoder accepts encodes. It refuses a value
instead of changing it: functions, userdata other than `json.null`, NaN and
infinities, tables that mix string and number keys, keys that are not strings or
whole positive numbers, tables that contain themselves, and arrays whose largest
index is above 1,000,000 when more than half of the indexes from 1 to that index
are missing. A value decoded from JSON is refused only in that last case, which
needs one array of more than 1,000,000 items with more than half of them `null`.
`encode(value)` returns the text and raises an
error for a refused value. `try_encode(value)` returns the text, or `nil` and the
reason.
Strings are written by the runtime JSON encoder, which replaces invalid UTF-8
bytes with U+FFFD. The JSON decoder drops object members whose value is `null`
and trailing `null` array items, so those decoded values encode like the values
without them.

## Live tool execution authority

Hosts with mutable subject authority bind their native identity resolver through the Agent dependency:

```yaml
parameters:
  - name: wippy.agent:execution_authority_imports
    value:
      execution_identity_resolver: app:execution_authority
  - name: wippy.agent:refresh_perms
    value: true
```

The imported `library.lua` uses the same contract as Dataflow:

```lua
capture(actor, scope) -> authority_context, error
resolve({subject_id, authority_only = true, actor_meta, authority_context}) -> actor, scope, error
```

`capture` receives the current native actor and scope when the tool caller is created. It returns a plain restriction descriptor that preserves every explicit narrowing ceiling, or an error when it cannot represent a restriction. Credentials remain in the host's stores. Agent keeps the descriptor in memory and never writes it to conversation context or stored tool arguments.

With both the binding and `refresh_perms: true`, `resolve` checks current subject status, memberships and credential restrictions at tool execution boundaries. Sequential tools refresh before each call. Parallel tools share one refresh per `caller:execute` batch, including a failed refresh; the next batch resolves again. Empty and invalid-only batches do not resolve. Permission changes during a parallel batch take effect at the next batch. Running tools are allowed to complete.

The resolver returns a native Security actor with the original subject ID and a native scope containing every captured ceiling. Agent still evaluates `funcs.call` separately for every tool and passes that scope unchanged to the callee. This local check is necessary because the native executor's explicit scope controls callee authority while its dispatch admission check uses the ambient frame.

Providers return errors through the contract result values. Agent fails closed and passes each native error unchanged, preserving its kind, retryability, details and cause. An unavailable provider returns retryable `Unavailable` from its owning boundary. Malformed results or changed subjects fail with `Invalid`. The next sequential call or parallel batch resolves again. A failed initial capture prevents dispatch for that caller; creating a new caller retries capture.

The host library runs under the calling frame and uses its own protected authority boundary for provider reads. Calling scopes with a resolver binding allow `registry.get` for `wippy.agent:execution_authority_settings`. Agent adds no wildcard permission or permission intersection. The optional binding defaults to an empty import map and `refresh_perms` defaults to false. Capture and resolution make no provider calls unless both are enabled. No stored frame, tool argument shape or schema migration changes.
