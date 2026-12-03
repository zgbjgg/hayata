# LLM Error Handling

Hayata provides a provider-independent error representation for LLM operations through the `hayata_llm_error` module.

The purpose is to give applications a consistent error contract regardless of the LLM provider being used, while exposing enough information to implement application-specific recovery policies.

## Normalized Error Structure

A normalized LLM error is represented as a map containing at least two fields:

```erlang
#{
    code => ErrorCode,
    retryable => Boolean
}
```

Additional fields may be included depending on the error source.

For example:

```erlang
#{
    code => rate_limited,
    retryable => true,
    http_status => 429,
    retry_after_ms => 5000
}
```

### Error fields

| Field | Type | Description |
|---|---|---|
| `code` | atom | Normalized error category. |
| `retryable` | boolean | Indicates whether retrying may be appropriate. |
| `http_status` | integer | HTTP status returned by the provider, when available. |
| `reason` | term | Underlying transport or failure reason, when available. |
| `retry_after_ms` | non-negative integer | Suggested delay obtained from the HTTP `Retry-After` header, when available and parseable. |

## Error Categories

Hayata defines the following normalized error codes:

| Code | Description |
|---|---|
| `invalid_request` | The request sent to the provider is invalid. |
| `unsupported_capability` | The requested operation or capability is not supported. |
| `authentication` | Authentication or authorization failed. |
| `rate_limited` | The provider rejected the request because of rate limiting. |
| `timeout` | The operation timed out. |
| `cancelled` | The operation was cancelled. |
| `provider_error` | A provider or transport-level failure occurred. |
| `invalid_response` | The provider returned a response that Hayata could not validate or normalize. |

## Retryability

The `retryable` field is metadata that helps applications decide whether an operation should be attempted again.

It does not trigger retries automatically.

### Default classification

The default classification implemented by `hayata_llm_error` is:

| Error code | Default retryable |
|---|---|
| `rate_limited` | `true` |
| `timeout` | `true` |
| All other codes | `false` |

Some HTTP and transport errors override this default classification.

### HTTP error classification

The HTTP error normalizer classifies responses as follows:

| HTTP status | Normalized code | Retryable |
|---|---|---|
| `400` | `invalid_request` | `false` |
| `401` | `authentication` | `false` |
| `403` | `authentication` | `false` |
| `408` | `timeout` | `true` |
| `425` | `provider_error` | `true` |
| `429` | `rate_limited` | `true` |
| `504` | `timeout` | `true` |
| Other `5xx` | `provider_error` | `true` |
| Other statuses | `provider_error` | `false` |

### Transport error classification

The following transport failures are considered retryable:

| Transport reason | Normalized code | Retryable |
|---|---|---|
| `timeout` | `timeout` | `true` |
| `{timeout, Reason}` | `timeout` | `true` |
| `econnrefused` | `provider_error` | `true` |
| `econnreset` | `provider_error` | `true` |
| `closed` | `provider_error` | `true` |
| `socket_closed_remotely` | `provider_error` | `true` |

Other transport errors are normalized as `provider_error` with `retryable = false` by default.

## Retry-After Support

When an HTTP response contains a valid numeric `Retry-After` header, Hayata exposes its value through `retry_after_ms`.

For example, an HTTP response containing:

```http
HTTP/1.1 429 Too Many Requests
Retry-After: 5
```

Can produce:

```erlang
#{
    code => rate_limited,
    retryable => true,
    http_status => 429,
    retry_after_ms => 5000
}
```

The header value is interpreted as seconds and converted to milliseconds.

The field is omitted when the header is absent or cannot be parsed.

Applications may use this value to determine how long to wait before scheduling another attempt.

## Handling Errors in an Application

Applications can inspect the normalized error returned by an LLM operation and implement their own recovery strategy.

For example:

```erlang
case hayata_llm:generate(Request, Config) of
    {ok, Response} ->
        {ok, Response};

    {error, #{retryable := true} = Error} ->
        logger:warning("Retryable LLM error: ~p", [Error]),
        {retry_later, Error};

    {error, #{retryable := false} = Error} ->
        logger:error("Non-retryable LLM error: ~p", [Error]),
        {error, Error}
end.
```

This example leaves the actual retry operation to the application.

### Implementing a Retry Policy

An application may implement a retry policy with:

- A maximum number of attempts.
- Exponential backoff.
- Random jitter to avoid synchronized retries.
- A maximum delay.
- Provider-specific rate-limit handling.
- Cancellation and execution deadlines.

A simplified policy could follow this logic:

```erlang
case Error of
    #{retryable := true, retry_after_ms := Delay} ->
        schedule_retry(Delay);

    #{retryable := true} ->
        schedule_retry_with_backoff();

    #{retryable := false} ->
        stop_retrying()
end.
```

These functions represent application-defined behavior, not built-in Hayata APIs.

## Important Considerations

### Retryability is not a guarantee

A retryable error means that another attempt may succeed. It does not guarantee that the underlying problem will disappear.

For example, a provider may continue returning rate-limit errors until its quota or rate limit becomes available again.

### Idempotency

Retrying an operation may have side effects.

For example, an application may invoke an external tool that creates an order, sends a payment, or modifies remote data.

If the connection fails after the external operation succeeds but before the result reaches Hayata, repeating the operation may execute it twice.

Applications are responsible for implementing idempotency mechanisms when required.

### No automatic retries

Hayata does not automatically repeat failed LLM operations.

The framework exposes normalized errors and retryability metadata so applications can implement recovery strategies appropriate to their execution model and business requirements.

This keeps retry policies under application control and avoids imposing assumptions about retry limits, timing, or external operation semantics.

## API Reference

The `hayata_llm_error` module exposes the following functions:

| Function | Description |
|---|---|
| `new/1` | Creates a normalized error using the default retryability classification. |
| `new/2` | Creates a normalized error with additional metadata or an explicit retryability override. |
| `from_http/3` | Normalizes an HTTP failure using its status and headers. |
| `from_transport/1` | Normalizes a transport failure. |
| `valid/1` | Checks whether a term conforms to the normalized error contract. |

### Custom error classification

Applications and adapters can use `new/2` to provide additional metadata or override the default retryability value:

```erlang
Error = hayata_llm_error:new(
    provider_error,
    #{
        retryable => true,
        reason => temporary_provider_failure
    }
).
```

The resulting error is:

```erlang
#{
    code => provider_error,
    retryable => true,
    reason => temporary_provider_failure
}
```

This allows adapters to classify provider-specific failures while preserving the common Hayata error contract.
