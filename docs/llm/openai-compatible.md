# OpenAI-compatible LLM adapter

This document describes Hayata's `hayata_openai_compatible` adapter. It targets the OpenAI-compatible **Chat Completions API** (`/chat/completions`) and is intended for services that expose that protocol, including self-hosted inference servers and hosted inference providers.

- Source: [`src/hayata_openai_compatible.erl`](../../src/hayata_openai_compatible.erl)
- Tests: [`test/hayata_openai_compatible_tests.erl`](../../test/hayata_openai_compatible_tests.erl)
- Adapter contract: [`src/hayata_llm_adapter.erl`](../../src/hayata_llm_adapter.erl)
- Shared error normalization: [`src/hayata_llm_error.erl`](../../src/hayata_llm_error.erl)
- Tool execution loop: [`src/hayata_tool_loop.erl`](../../src/hayata_tool_loop.erl)
- Provider implementation guide: [`adding-a-provider.md`](adding-a-provider.md)

## Scope and capabilities

The adapter implements the Hayata LLM adapter contract and translates normalized Hayata requests to Chat Completions requests. Its intended capabilities are:

| Capability | Support |
| --- | --- |
| Text generation | Supported |
| Tool calling | Supported by the adapter; the selected model/server must support it |
| Streaming | Supported through Server-Sent Events (SSE) |
| Structured output | Not advertised as a separate capability |
| Embeddings | Not supported by this adapter |
| Input modality | Text |
| Output modality | Text |

Capabilities describe adapter functionality, not feature availability for every model or server. A provider may implement only part of the OpenAI-compatible protocol. In particular, tool calling, streaming, and optional request fields must be checked against the target server and model.

## Compatible services

The adapter is designed for services exposing the Chat Completions-compatible endpoint. Common examples include:

- **Ollama**, using its OpenAI compatibility endpoint.
- **Groq**, using its OpenAI-compatible API endpoint.
- **vLLM**, when started with its OpenAI-compatible API server.
- Other hosted or self-hosted servers that implement compatible Chat Completions request, response, tool-call, and SSE shapes.

This is protocol-level compatibility, not a claim that every release, model, or deployment of those services has been tested or supports every capability. Some servers require an API key, some accept a placeholder key, and some local servers do not require one. Some differ in tool-call streaming, usage chunks, error payloads, or optional parameters. Configure and test the exact endpoint/model combination used by your application.

## Configuration

Pass a configuration map to `capabilities/1`, `generate/2`, or `generate_stream/3`.

| Key | Required | Description |
| --- | --- | --- |
| `base_url` | No | Base URL of the compatible API. The default is intended for an OpenAI-compatible `/v1` API. |
| `api_key` | No | Non-empty binary API key. Omit it for local services that do not require authentication. |
| `headers` | No | Additional HTTP headers for gateways or provider-specific authentication. |
| `chat_completions_path` | No | Path to the Chat Completions endpoint; defaults to `/chat/completions`. |
| `timeout` | No | Positive request timeout in milliseconds. |
| `connect_timeout` | No | Positive connection timeout in milliseconds. |

The adapter sends JSON requests to the configured Chat Completions endpoint using Erlang's `httpc`. When `api_key` is present, it is used as a Bearer token. Additional headers can be used for providers with gateway-specific requirements. Do not put secrets in source control or log the configured headers.

### Ollama example

For an Ollama instance exposing the OpenAI-compatible API locally:

```erlang
Config = #{
    base_url => <<"http://localhost:11434/v1">>,
    timeout => 120000,
    connect_timeout => 5000
}.
```

Select a model available in that Ollama installation in the request's `model` field. Omit `api_key` when the endpoint does not require one.

### Groq example

```erlang
Config = #{
    base_url => <<"https://api.groq.com/openai/v1">>,
    api_key => <<"YOUR_GROQ_API_KEY">>,
    timeout => 60000,
    connect_timeout => 10000
}.
```

Use a model identifier currently enabled for your Groq account. Do not assume that every model supports tool calling or the same streaming features.

### vLLM example

For a vLLM server listening locally and exposing `/v1/chat/completions`:

```erlang
Config = #{
    base_url => <<"http://localhost:8000/v1">>,
    timeout => 120000,
    connect_timeout => 5000
}.
```

If the vLLM server has API-key authentication enabled, provide `api_key` according to that server's configuration. The model value must match a model served by that vLLM instance.

## Normalized request format

The adapter accepts Hayata's provider-neutral request map. A request must contain a binary `model` and a list of `messages`.

```erlang
Request = #{
    model => <<"your-model-id">>,
    messages => [
        #{
            role => system,
            content => [
                #{type => text, text => <<"You are a helpful assistant.">>}
            ]
        },
        #{
            role => user,
            content => [
                #{type => text, text => <<"What is the weather in Puebla?">>}
            ]
        }
    ]
}.
```

The normalized roles are `system`, `developer`, `user`, `assistant`, and `tool`. Text content blocks use `#{type => text, text => Binary}`. Unsupported roles or content shapes must be rejected rather than silently discarded.

The adapter converts the messages to the Chat Completions `messages` array. Provider-specific payload details remain inside `hayata_openai_compatible`; the generic Hayata tool loop does not need to know which provider is being used.

## Tool calling

A Hayata tool definition has a name, description, JSON-like parameter schema, and a handler. The handler is used by `hayata_tool` and must not be serialized into the provider request.

```erlang
WeatherTool = #{
    name => <<"get_weather">>,
    description => <<"Gets the current weather for a city.">>,
    parameters => #{
        type => object,
        properties => #{
            city => #{
                type => string,
                description => <<"City to look up.">>
            }
        },
        required => [<<"city">>]
    },
    handler => fun(Arguments) ->
        City = maps:get(<<"city">>, Arguments),
        {ok, #{city => City, temperature => 22}}
    end
}.
```

The adapter converts definitions to the Chat Completions function-tool representation. A tool call is normalized to a map containing a non-empty `id`, a non-empty `name`, and decoded map `arguments`. Invalid JSON arguments, non-object arguments, or any malformed call reject the complete response so that the tool loop cannot execute only a subset of the calls.

Use Hayata's provider-neutral tool loop to execute tools and submit their results in the next model request:

```erlang
LLM = fun(LLMRequest) ->
    hayata_openai_compatible:generate(LLMRequest, Config)
end,

Result = hayata_tool_loop:run(
    LLM,
    Request,
    [WeatherTool],
    5
).
```

The adapter serializes assistant tool calls and tool results in Chat Completions conversation-history format, preserving the relationship through the tool-call ID. It does not execute handlers. Tool execution, validation, and iteration limits remain the responsibility of `hayata_tool` and `hayata_tool_loop`.

The provider and selected model must support function/tool calling. OpenAI-compatible endpoints do not guarantee that feature merely because they accept Chat Completions requests.

## Normalized responses

A successful generation returns `{ok, Response}`. The response follows Hayata's normalized shape:

- `message`: an assistant message containing text content and, when requested, normalized `tool_calls`.
- `finish_reason`: mapped to Hayata's `stop`, `length`, `tool_calls`, or `content_filter` values.
- `id`: the provider response ID when supplied by the server.

When a response contains both assistant text and tool calls, both must be preserved. Tool-call arguments must decode to a JSON object. The adapter must reject unsupported or malformed finish reasons and unexpected response structures as normalized errors.

## Streaming

Call `hayata_openai_compatible:generate_stream/3` with a one-argument consumer function. The adapter requests streaming Chat Completions and parses Server-Sent Events. Chat Completions streaming commonly sends JSON `data:` records and a terminal `[DONE]` marker; actual chunk boundaries at the HTTP transport level are not guaranteed to align with SSE event boundaries.

The adapter normalizes stream events to Hayata's event contract. Each event contains `type`, `generation_id`, and `data`. A generation uses one stable `generation_id` throughout the stream. Supported normalized event types are:

- `message_started`
- `content_delta`
- `tool_call_started`
- `tool_call_delta`
- `tool_call_completed`
- `message_completed`
- `generation_completed`
- `generation_failed`

Text and tool-call data can arrive in multiple fragments. Tool-call indexes, IDs, names, and argument fragments must be assembled before constructing the final normalized response. Providers may send a final usage-only chunk or omit usage information; usage metadata is not required to normalize the assistant response.

The consumer must return `ok` to continue. Returning `{error, Reason}` cancels the stream. A consumer exception, invalid consumer return, malformed SSE payload, inconsistent generation ID, or stream ending without a valid terminal response must result in a normalized error. The adapter must stop delivering events after consumer cancellation or terminal completion.

```erlang
Consumer = fun(Event) ->
    io:format("LLM event: ~p~n", [Event]),
    ok
end,

Result = hayata_openai_compatible:generate_stream(
    Request,
    Config,
    Consumer
).
```

Streaming support varies across compatible servers and models, especially for tool-call deltas. Verify streaming and tool-call streaming against the actual deployment rather than assuming identical behavior across providers.

## Normalized errors

Errors use the shared Hayata vocabulary from `hayata_llm_adapter` and the shared `hayata_llm_error` helper. The normalized codes are:

- `invalid_request`
- `unsupported_capability`
- `authentication`
- `rate_limited`
- `timeout`
- `cancelled`
- `provider_error`
- `invalid_response`

HTTP statuses and transport failures are mapped to the shared error shape, including the mandatory `retryable` metadata. The adapter does not automatically retry requests; applications and agent policies may use `retryable` and `retry_after_ms` to make that decision.

Typical mappings include:

| Condition | Normalized code |
| --- | --- |
| Invalid local configuration or normalized request | `invalid_request` |
| HTTP 401 or 403 | `authentication` |
| HTTP 429 | `rate_limited` |
| Timeout / HTTP 408 or 504 | `timeout` |
| Malformed JSON or unexpected response shape | `invalid_response` |
| Other provider HTTP failures | `provider_error` |
| Consumer cancellation | `cancelled` |

Provider-specific error bodies are not part of Hayata's public error contract. Do not rely on provider-specific body fields being preserved, and do not expose API keys, authorization headers, or sensitive request payloads in errors or logs.

## Tests and local verification

Run the focused adapter tests and then the full repository suite:

```sh
rebar3 eunit --module=hayata_openai_compatible_tests
rebar3 eunit
```

Tests should use a local HTTP server or an injected transport and must not require live provider accounts, external network access, or paid inference requests. The adapter test suite should cover:

- capabilities and configuration validation, including API-key-free local configuration;
- normalized request conversion and JSON serialization;
- text response normalization and finish-reason mapping;
- tool definitions, single and multiple tool calls, malformed arguments, and tool-call conversation history;
- HTTP authentication, rate-limit, timeout, client-error, and server-error mapping;
- SSE parsing across fragmented transport chunks and multiple events;
- text and tool-call deltas, stable generation IDs, terminal events, and final response assembly;
- consumer cancellation, malformed events, missing completion, and transport failure.

A local mock-server test validates the adapter's protocol handling. It does not certify compatibility with every model or release of Ollama, Groq, vLLM, or another OpenAI-compatible service. Add provider-specific integration tests when making a compatibility claim for a particular deployment.
