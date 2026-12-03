
-module(hayata_llm_error_tests).

-include_lib("eunit/include/eunit.hrl").

http_request_timeout_is_retryable_test() ->
    ?assertEqual(
        #{
            code => timeout,
            retryable => true,
            http_status => 408
        },
        hayata_llm_error:from_http(408, [], undefined)
    ).

http_too_early_is_retryable_test() ->
    ?assertEqual(
        #{
            code => provider_error,
            retryable => true,
            http_status => 425
        },
        hayata_llm_error:from_http(425, [], undefined)
    ).

retry_after_seconds_are_converted_to_milliseconds_test() ->
    ?assertEqual(
        #{
            code => rate_limited,
            retryable => true,
            http_status => 429,
            retry_after_ms => 5000
        },
        hayata_llm_error:from_http(
            429,
            [{"retry-after", "5"}],
            undefined
        )
    ).

retry_after_invalid_value_is_ignored_test() ->
    ?assertEqual(
        #{
            code => rate_limited,
            retryable => true,
            http_status => 429
        },
        hayata_llm_error:from_http(
            429,
            [{"retry-after", "invalid"}],
            undefined
        )
    ).
