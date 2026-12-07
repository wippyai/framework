local logger = require("logger")

local output = {}

---------------------------
-- Type Aliases
---------------------------

type ErrorInfo = {
    type: string,
    message: string,
    code: any?,
}

type OutputChunk = {
    type: string,
    content: string?,
    kind: string?,
    error: ErrorInfo?,
    name: string?,
    arguments: string?,
    id: string?,
    meta: table?,
    usage: UsageInfo?,
}

type UsageInfo = {
    prompt_tokens: number,
    completion_tokens: number,
    thinking_tokens: number,
    cache_write_tokens: number,
    cache_read_tokens: number,
    total_tokens: number,
    cache_write_by_ttl: {[string]: number}?,
}

type DoneMeta = {
    finish_reason: string?,
    model: string?,
}

type Streamer = {
    pid: string,
    topic: string,
    buffer: string,
    buffer_size: number,
    sent_any: boolean,
    send_content: (self: Streamer, text: string) -> boolean,
    send_thinking: (self: Streamer, text: string, kind: string?) -> boolean,
    send_tool_call: (self: Streamer, name: string, arguments: string, id: string?) -> boolean,
    send_error: (self: Streamer, type: string, message: string, code: any?) -> boolean,
    send_done: (self: Streamer, meta: DoneMeta?) -> boolean,
    buffer_content: (self: Streamer, text: string?) -> boolean,
    flush: (self: Streamer) -> boolean,
}

---------------------------
-- Chunk Types
---------------------------

-- Result type identifiers
output.TYPE = {
    CONTENT = "chunk",       -- Regular text content
    TOOL_CALL = "tool_call", -- Tool call request
    ERROR = "error",         -- Error
    THINKING = "thinking",   -- Thinking process
    DONE = "done"           -- Completion marker
}

-- Error type constants
output.ERROR_TYPE = {
    INVALID_REQUEST = "invalid_request",
    AUTHENTICATION = "authentication_error",
    RATE_LIMIT = "rate_limit_exceeded",
    PAYMENT_REQUIRED = "payment_required",
    SERVER_ERROR = "server_error",
    CONTEXT_LENGTH = "context_length_exceeded",
    CONTEXT_WINDOW = "context_window",
    CONTENT_FILTER = "content_filtered",
    TIMEOUT = "timeout_error",
    MODEL_ERROR = "model_error",
    NETWORK_ERROR = "network_error"
}

-- Map LLM error types to structured error kinds and retryable flags
output.ERROR_KIND_MAP = {
    [output.ERROR_TYPE.RATE_LIMIT]      = { kind = errors.RATE_LIMITED,     retryable = true },
    [output.ERROR_TYPE.SERVER_ERROR]    = { kind = errors.UNAVAILABLE,      retryable = true },
    [output.ERROR_TYPE.TIMEOUT]         = { kind = errors.TIMEOUT,          retryable = true },
    [output.ERROR_TYPE.NETWORK_ERROR]   = { kind = errors.UNAVAILABLE,      retryable = true },
    [output.ERROR_TYPE.INVALID_REQUEST] = { kind = errors.INVALID,          retryable = false },
    [output.ERROR_TYPE.AUTHENTICATION]  = { kind = errors.PERMISSION_DENIED, retryable = false },
    [output.ERROR_TYPE.PAYMENT_REQUIRED] = { kind = errors.PERMISSION_DENIED, retryable = false },
    [output.ERROR_TYPE.MODEL_ERROR]     = { kind = errors.NOT_FOUND,        retryable = false },
    [output.ERROR_TYPE.CONTEXT_LENGTH]  = { kind = errors.INVALID,          retryable = false },
    [output.ERROR_TYPE.CONTEXT_WINDOW]  = { kind = errors.INVALID,          retryable = false },
    [output.ERROR_TYPE.CONTENT_FILTER]  = { kind = errors.INVALID,          retryable = false },
}

type StructuredError = any
type ClassifyError = (http_err: any?) -> (string, string, table?)
type ErrorContract = {
    model: string?,
    _provider_id: string?,
}
type ErrorBuilder = {
    _operation: string,
    _provider: string?,
    _contract: ErrorContract?,
    _classifier: ClassifyError?,
    _kind: string?,
    _message: string?,
    _details: table?,
    _http_err: any?,
    _has_http_err: boolean?,
    _tokens: table?,
    _finish_reason: string?,
    classifier:    (self: ErrorBuilder, fn: ClassifyError) -> ErrorBuilder,
    with_contract: (self: ErrorBuilder, contract_args: ErrorContract) -> ErrorBuilder,
    kind:          (self: ErrorBuilder, k: string) -> ErrorBuilder,
    message:       (self: ErrorBuilder, m: string) -> ErrorBuilder,
    details:       (self: ErrorBuilder, d: table) -> ErrorBuilder,
    from:          (self: ErrorBuilder, http_err: any?) -> ErrorBuilder,
    response:      (self: ErrorBuilder, tokens: table?, finish_reason: string?) -> ErrorBuilder,
    build:         (self: ErrorBuilder) -> StructuredError,
}
type ErrorBuilderFactory = (arg: ErrorContract?) -> ErrorBuilder

-- Internal: turn (kind, message, details) into a stdlib `errors` value
-- and log at the single observability point.
local function build_error(kind_type: string?, message: string?, details: table?): StructuredError
    local error_type = kind_type or output.ERROR_TYPE.SERVER_ERROR
    local mapping = output.ERROR_KIND_MAP[error_type] or
        { kind = errors.UNKNOWN, retryable = false }

    details = details or {}
    local d = details :: any
    d.error_type = error_type

    local err = errors.new({
        message = message or "LLM error",
        kind = mapping.kind,
        retryable = mapping.retryable,
        details = details
    })

    local log = logger:named("llm")
    log:warn("llm provider error", {
        kind = mapping.kind,
        retryable = mapping.retryable,
        provider = d.provider,
        operation = d.operation,
        model = d.model,
        message = message,
        details = details
    })

    return err
end

local ErrorBuilder = {}
ErrorBuilder.__index = ErrorBuilder

function ErrorBuilder:with_contract(contract_args: ErrorContract): ErrorBuilder
    self._contract = contract_args
    return self
end

function ErrorBuilder:classifier(fn: ClassifyError): ErrorBuilder
    self._classifier = fn
    return self
end

function ErrorBuilder:kind(k: string): ErrorBuilder
    self._kind = k
    return self
end

function ErrorBuilder:message(m: string): ErrorBuilder
    self._message = m
    return self
end

function ErrorBuilder:details(d: table): ErrorBuilder
    self._details = d
    return self
end

function ErrorBuilder:from(http_err: any?): ErrorBuilder
    self._http_err = http_err
    self._has_http_err = true  -- distinguishes :from(nil) from "never called"
    return self
end

-- Attach the provider reply's usage and finish reason to this call's error.
function ErrorBuilder:response(tokens: table?, finish_reason: string?): ErrorBuilder
    self._tokens = tokens
    self._finish_reason = finish_reason
    return self
end

function ErrorBuilder:build(): StructuredError
    local s = self :: any
    -- Snapshot per-call state, then reset so the builder is reusable.
    local kind_type    = s._kind
    local message      = s._message
    local details      = s._details
    local http_err     = s._http_err
    local has_http_err = s._has_http_err
    local tokens = s._tokens
    local finish_reason = s._finish_reason

    s._kind         = nil
    s._message      = nil
    s._details      = nil
    s._http_err     = nil
    s._has_http_err = false
    s._tokens = nil
    s._finish_reason = nil

    local merged_details = {}

    if type(http_err) == "table" and http_err.error_type == output.ERROR_TYPE.INVALID_REQUEST then
        kind_type = kind_type or output.ERROR_TYPE.INVALID_REQUEST
    end

    -- 1. Provider-specific classifier on HTTP / transport error if `:from(...)` was called.
    if has_http_err and s._classifier then
        local c_kind, c_message, c_details = s._classifier(http_err)
        kind_type = kind_type or c_kind
        message   = message   or c_message
        if c_details then
            for k, v in pairs(c_details) do merged_details[k] = v end
        end
    end

    -- 2. Provider-specific overrides on top.
    if details then
        for k, v in pairs(details) do merged_details[k] = v end
    end

    -- 3. Builder-level context (provider / operation / model from contract,
    -- usage and finish reason of the received response).
    local md = merged_details :: any
    md.provider  = s._provider
    md.operation = s._operation
    if md.tokens == nil then md.tokens = tokens end
    if md.finish_reason == nil then md.finish_reason = finish_reason end
    if s._contract and s._contract.model then
        md.model = s._contract.model
    end

    return build_error(kind_type or output.ERROR_TYPE.SERVER_ERROR, message :: string?, merged_details)
end

local function builder_factory(operation: string): ErrorBuilderFactory
    return function(arg: ErrorContract?): ErrorBuilder
        local a = arg or {}
        local self = {
            _operation = operation,
            _provider = a._provider_id,
            _contract = a,
            _classifier = nil,
            _kind = nil,
            _message = nil,
            _details = nil,
            _http_err = nil,
            _has_http_err = false,
            _tokens = nil,
            _finish_reason = nil,
        }
        return setmetatable(self, ErrorBuilder) :: ErrorBuilder
    end
end

output.errors = {
    generate          = builder_factory("generate"),
    structured_output = builder_factory("structured_output"),
    embed             = builder_factory("embed"),
    evaluate        = builder_factory("evaluate"),
    status            = builder_factory("status"),
} :: {
    generate:          ErrorBuilderFactory,
    structured_output: ErrorBuilderFactory,
    embed:             ErrorBuilderFactory,
    evaluate:        ErrorBuilderFactory,
    status:            ErrorBuilderFactory,
}

-- Finish/stop reason constants
output.FINISH_REASON = {
    STOP = "stop",               -- Normal completion
    LENGTH = "length",           -- Reached max tokens
    CONTENT_FILTER = "filtered", -- Content filtered
    TOOL_CALL = "tool_call",     -- Tool/function call
    CANCELLED = "cancelled",     -- Caller cancelled the in-flight call
    ERROR = "error"              -- Other error
}

---------------------------
-- Core Formatting Functions
---------------------------

-- Format an error object
function output.error(err_type: string, message: string, code: any?): OutputChunk
    return {
        type = output.TYPE.ERROR,
        error = {
            type = err_type or output.ERROR_TYPE.SERVER_ERROR,
            message = message or "Unknown error",
            code = code
        }
    }
end

-- Format a content response
function output.content(text: string): OutputChunk
    return {
        type = output.TYPE.CONTENT,
        content = text
    }
end

-- Format a thinking response
function output.thinking(content: string, kind: string?): OutputChunk
    return {
        type = output.TYPE.THINKING,
        content = content,
        kind = (kind == "summary" or kind == "text" or kind == "progress") and kind or nil
    }
end

-- Format a tool call response
function output.tool_call(name: string, arguments: string, id: string?): OutputChunk
    return {
        type = output.TYPE.TOOL_CALL,
        name = name,
        arguments = arguments,
        id = id
    }
end

-- Format a done/completion response
function output.done(meta: DoneMeta?): OutputChunk
    return {
        type = output.TYPE.DONE,
        meta = meta or {}
    }
end

-- Create usage information
function output.usage(prompt_tokens: number?, completion_tokens: number?, thinking_tokens: number?, cache_write_tokens: number?, cache_read_tokens: number?): UsageInfo
    return {
        prompt_tokens = prompt_tokens or 0,
        completion_tokens = completion_tokens or 0,
        thinking_tokens = thinking_tokens or 0,
        cache_write_tokens = cache_write_tokens or 0,
        cache_read_tokens = cache_read_tokens or 0,
        total_tokens = (prompt_tokens or 0) + (completion_tokens or 0) + (thinking_tokens or 0)
    }
end

-- Wrap an LLM result
function output.wrap(result_type: string, content: any, usage_info: UsageInfo?): OutputChunk
    local wrapped = {
        type = result_type
    }

    if result_type == output.TYPE.CONTENT then
        wrapped.content = content
    elseif result_type == output.TYPE.TOOL_CALL then
        if type(content) == "table" then
            wrapped.name = content.name
            wrapped.arguments = content.arguments
            wrapped.id = content.id
        else
            wrapped.name = "unknown"
            wrapped.arguments = content
        end
    elseif result_type == output.TYPE.ERROR then
        wrapped.error = content
    elseif result_type == output.TYPE.THINKING then
        wrapped.content = content
    elseif result_type == output.TYPE.DONE then
        wrapped.meta = content
    end

    if usage_info then
        wrapped.usage = usage_info
    end

    return wrapped :: OutputChunk
end

---------------------------
-- Streaming Functions
---------------------------

-- Create a new streamer for a specific PID
function output.streamer(pid: string?, topic: string?, buffer_size: number?): (Streamer?, string?)
    if not pid then
        return nil, "PID is required for streamer"
    end

    local streamer = {
        pid = pid,
        topic = topic or "llm_response",
        buffer = "",
        buffer_size = buffer_size or 10, -- Default buffer size
        sent_any = false
    }

    local target_pid = tostring(pid)
    local target_topic = tostring(topic or "llm_response")

    local function deliver(self: Streamer, chunk: OutputChunk): boolean
        local sent = process.send(target_pid, target_topic, chunk)
        if sent then
            self.sent_any = true
        end
        return sent
    end

    -- Send content chunk
    streamer.send_content = function(self: Streamer, text: string): boolean
        return deliver(self, output.content(text))
    end

    -- Send thinking chunk
    streamer.send_thinking = function(self: Streamer, text: string, kind: string?): boolean
        return deliver(self, output.thinking(text, kind))
    end

    -- Send tool call chunk
    streamer.send_tool_call = function(self: Streamer, name: string, arguments: string, id: string?): boolean
        return deliver(self, output.tool_call(name, arguments, id))
    end

    -- Send error chunk
    streamer.send_error = function(self: Streamer, err_type: string, message: string, code: any?): boolean
        return deliver(self, output.error(err_type, message, code))
    end

    -- Send done chunk
    streamer.send_done = function(self: Streamer, meta: DoneMeta?): boolean
        return deliver(self, output.done(meta))
    end

    -- Buffer content and send when a natural break is detected
    streamer.buffer_content = function(self: Streamer, text: string?): boolean
        self.buffer = self.buffer .. (text or "")

        -- Stream chunks when buffer is larger than buffer_size or sentence appears complete
        if self.buffer_size > 0 and (#self.buffer >= self.buffer_size or self.buffer:match("[%.%!%?]%s*$")) then
            deliver(self, output.content(self.buffer))
            self.buffer = ""
            return true
        end

        return false
    end

    -- Flush any remaining buffered content
    streamer.flush = function(self: Streamer): boolean
        if #self.buffer > 0 then
            deliver(self, output.content(self.buffer))
            self.buffer = ""
            return true
        end
        return false
    end

    return streamer :: Streamer
end

local function set_detail(details: { [string]: any }, key: string, value: any)
    details[key] = value
end

function output.send_or_defer_error(streamer: any, err_type: string, message: string): ErrorInfo?
    if streamer.sent_any == true then
        streamer:send_error(err_type, message, nil)
        return nil
    end
    return { type = err_type, message = message }
end

function output.stream_error_details(started: boolean, deferred: ErrorInfo?): { [string]: any }
    local details: { [string]: any } = {}
    set_detail(details, "stream_started", started)
    if deferred then
        set_detail(details, "deferred_error_type", deferred.type)
        set_detail(details, "deferred_error_message", deferred.message)
    end
    return details
end

-- Message injected into conversation when LLM output is truncated mid-tool-call
-- The driver error for a request whose mapped conversation holds nothing to answer.
output.NO_TURN_MESSAGE = "Request has no conversation turn: every message is instructions or blank"

output.TRUNCATION_MSG = "Your previous response was truncated because it exceeded the maximum token limit. The tool calls you attempted were incomplete and have been discarded. Please retry with a shorter response. Break your work into smaller steps if needed."

-- Detect LLM responses cut off by the token limit that produced nothing
-- usable: partial tool calls, or no tool calls and no content at all (the
-- whole budget can burn inside thinking before any deliverable output).
-- A length-cut response that still carries text is a partial answer and is
-- returned to the caller as such.
function output.detect_truncation(result)
    if not result then return false end
    if result.finish_reason ~= output.FINISH_REASON.LENGTH then return false end
    if result.tool_calls and #result.tool_calls > 0 then return true end
    local content = result.content
    if content == nil or content == "" then
        content = result.result
    end
    return content == nil or content == ""
end

return output
