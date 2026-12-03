-module(hayata_llm_error).

-export([
    new/1,
    new/2,
    from_http/3,
    from_transport/1,
    valid/1
]).

-type error_code() ::
    invalid_request |
    unsupported_capability |
    authentication |
    rate_limited |
    timeout |
    cancelled |
    provider_error |
    invalid_response.

-type normalized_error() :: #{
    code := error_code(),
    retryable := boolean(),
    atom() => term()
}.

-export_type([normalized_error/0]).

-spec new(error_code()) -> normalized_error().
new(Code) ->
    new(Code, #{}).

-spec new(error_code(), map()) -> normalized_error().
new(Code, Extra) when is_map(Extra) ->
    Error = maps:merge(
        #{retryable => default_retryable(Code)},
        Extra
    ),
    Error#{code => Code}.

-spec default_retryable(error_code()) -> boolean().
default_retryable(rate_limited) ->
    true;
default_retryable(timeout) ->
    true;
default_retryable(_Code) ->
    false.

-spec from_http(integer(), list(), term()) -> normalized_error().
from_http(Status, Headers, _Body) ->
    Extra = retry_after(Headers),
    case Status of
        400 ->
            new(invalid_request, #{http_status => Status});
        401 ->
            new(authentication, #{http_status => Status});
        403 ->
            new(authentication, #{http_status => Status});
        408 ->
            new(timeout, Extra#{http_status => Status});
        425 ->
            new(provider_error, Extra#{
                http_status => Status,
                retryable => true
            });
        429 ->
            new(rate_limited, Extra#{http_status => Status});
        504 ->
            new(timeout, Extra#{http_status => Status});
        S when S >= 500, S =< 599 ->
            new(provider_error, Extra#{
                http_status => S,
                retryable => true
            });
        S ->
            new(provider_error, #{http_status => S})
    end.

-spec from_transport(term()) -> normalized_error().
from_transport(timeout) ->
    new(timeout, #{reason => timeout});
from_transport({timeout, _Reason}) ->
    new(timeout, #{reason => timeout});
from_transport(econnrefused) ->
    new(provider_error, #{
        retryable => true,
        reason => econnrefused
    });
from_transport(econnreset) ->
    new(provider_error, #{
        retryable => true,
        reason => econnreset
    });
from_transport(closed) ->
    new(provider_error, #{
        retryable => true,
        reason => closed
    });
from_transport(socket_closed_remotely) ->
    new(provider_error, #{
        retryable => true,
        reason => socket_closed_remotely
    });
from_transport(Reason) ->
    new(provider_error, #{reason => Reason}).

-spec valid(term()) -> boolean().
valid(#{code := Code, retryable := Retryable}) ->
    valid_code(Code) andalso is_boolean(Retryable);
valid(_) ->
    false.

-spec valid_code(term()) -> boolean().
valid_code(Code) ->
    lists:member(
        Code,
        [
            invalid_request,
            unsupported_capability,
            authentication,
            rate_limited,
            timeout,
            cancelled,
            provider_error,
            invalid_response
        ]
    ).

-spec retry_after(list()) -> map().
retry_after(Headers) ->
    case find_retry_after(Headers) of
        undefined ->
            #{};
        Value ->
            case parse_retry_after(Value) of
                {ok, Milliseconds} ->
                    #{retry_after_ms => Milliseconds};
                error ->
                    #{}
            end
    end.

-spec find_retry_after(list()) -> term().
find_retry_after([]) ->
    undefined;
find_retry_after([{Name, Value} | Rest]) ->
    case lower_header_name(Name) of
        "retry-after" ->
            Value;
        _ ->
            find_retry_after(Rest)
    end;
find_retry_after([_ | Rest]) ->
    find_retry_after(Rest).

-spec lower_header_name(term()) -> string().
lower_header_name(Name) when is_atom(Name) ->
    string:lowercase(atom_to_list(Name));
lower_header_name(Name) when is_binary(Name) ->
    string:lowercase(binary_to_list(Name));
lower_header_name(Name) when is_list(Name) ->
    string:lowercase(Name);
lower_header_name(_Name) ->
    "".

-spec parse_retry_after(term()) -> {ok, non_neg_integer()} | error.
parse_retry_after(Value) when is_integer(Value), Value >= 0 ->
    {ok, Value * 1000};
parse_retry_after(Value) when is_binary(Value) ->
    parse_retry_after(binary_to_list(Value));
parse_retry_after(Value) when is_list(Value) ->
    try list_to_integer(string:trim(Value)) of
        Seconds when Seconds >= 0 ->
            {ok, Seconds * 1000};
        _ ->
            error
    catch
        _:_ ->
            error
    end;
parse_retry_after(_Value) ->
    error.
