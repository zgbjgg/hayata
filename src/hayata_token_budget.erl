-module(hayata_token_budget).

-export([
    count/2,
    validate/3,
    validate_budget/1
]).

-export_type([
    count_source/0,
    budget_result/0
]).

-type count_source() :: adapter | estimated.

-type budget_result() :: #{
    input_tokens := non_neg_integer(),
    available_input_tokens := non_neg_integer(),
    source := count_source()
}.

-define(TEXT_BYTES_PER_TOKEN, 3).
-define(MESSAGE_OVERHEAD, 4).
-define(MAP_OVERHEAD, 4).
-define(IMAGE_TOKEN_ESTIMATE, 1024).
-define(AUDIO_TOKEN_ESTIMATE, 2048).
-define(VIDEO_TOKEN_ESTIMATE, 2048).

%% @doc Counts the tokens in a normalized LLM request.
%%
%% The adapter may optionally export count_tokens/2.
%% If the callback is unavailable or fails, an internal estimate
%% is used.
-spec count(map(), map()) ->
    {ok, #{tokens := non_neg_integer(), source := count_source()}} |
    {error, term()}.
count(Config, Request)
        when is_map(Config), is_map(Request) ->
    case maps:get(messages, Request, undefined) of
        Messages when is_list(Messages) ->
            case adapter_count(Config, Request) of
                {ok, Tokens} ->
                    {ok, #{tokens => Tokens, source => adapter}};
                error ->
                    estimate(
                        Messages,
                        maps:get(tools, Request, [])
                    )
            end;
        _Other ->
            {error, invalid_request}
    end;
count(_Config, _Request) ->
    {error, invalid_request}.

%% @doc Validates the input token budget against the model context window.
%%
%% The budget must contain context_window_tokens, max_output_tokens
%% and safety_margin_tokens.
-spec validate(map(), map(), map()) ->
    {ok, budget_result()} | {error, term()}.
validate(Config, Request, Budget) when is_map(Budget) ->
    case validate_budget(Budget) of
        {ok, ContextWindow, MaxOutput, SafetyMargin} ->
            case count(Config, Request) of
                {ok, #{tokens := InputTokens, source := Source}} ->
                    AvailableInput = ContextWindow -
                        MaxOutput -
                        SafetyMargin,

                    case InputTokens =< AvailableInput of
                        true ->
                            {ok, #{
                                input_tokens => InputTokens,
                                available_input_tokens => AvailableInput,
                                source => Source
                            }};
                        false ->
                            {error, {
                                context_window_exceeded,
                                #{
                                    input_tokens => InputTokens,
                                    available_input_tokens =>
                                        AvailableInput,
                                    context_window_tokens =>
                                        ContextWindow,
                                    max_output_tokens => MaxOutput,
                                    safety_margin_tokens => SafetyMargin
                                }
                            }}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end;
validate(_Config, _Request, _Budget) ->
    {error, invalid_budget}.

-spec adapter_count(map(), map()) ->
    {ok, non_neg_integer()} | error.
adapter_count(Config, Request) ->
    case maps:get(adapter, Config, undefined) of
        Adapter when is_atom(Adapter) ->
            case code:ensure_loaded(Adapter) of
                {module, Adapter} ->
                    case erlang:function_exported(
                        Adapter,
                        count_tokens,
                        2
                    ) of
                        true ->
                            call_adapter_counter(
                                Adapter,
                                Request,
                                maps:get(provider_config, Config, #{})
                            );
                        false ->
                            error
                    end;
                {error, _Reason} ->
                    error
            end;
        _Other ->
            error
    end.

-spec call_adapter_counter(module(), map(), map()) ->
    {ok, non_neg_integer()} | error.
call_adapter_counter(Adapter, Request, ProviderConfig) ->
    try Adapter:count_tokens(Request, ProviderConfig) of
        {ok, Tokens} when is_integer(Tokens), Tokens >= 0 ->
            {ok, Tokens};
        _Other ->
            error
    catch
        _Class:_Reason ->
            error
    end.

-spec estimate([map()], [map()]) ->
    {ok, #{tokens := non_neg_integer(), source := estimated}}.
estimate(Messages, Tools) ->
    MessageTokens = lists:sum([
        ?MESSAGE_OVERHEAD + estimate_term(Message)
        || Message <- Messages
    ]),
    ToolTokens = estimate_term(Tools),

    {ok, #{
        tokens => MessageTokens + ToolTokens,
        source => estimated
    }}.

-spec estimate_term(term()) -> non_neg_integer().
estimate_term(Value) when is_binary(Value) ->
    bytes_to_tokens(byte_size(Value));
estimate_term(Value) when is_map(Value) ->
    map_overhead(Value) + estimate_map_values(Value);
estimate_term(Value) when is_list(Value) ->
    lists:sum([estimate_term(Item) || Item <- Value]);
estimate_term(Value) when is_integer(Value) ->
    4;
estimate_term(Value) when is_float(Value) ->
    4;
estimate_term(Value) when is_atom(Value) ->
    1;
estimate_term(_Value) ->
    16.

-spec map_overhead(map()) -> non_neg_integer().
map_overhead(Map) ->
    Type = maps:get(type, Map, undefined),

    ?MAP_OVERHEAD + block_overhead(Type).

-spec block_overhead(atom()) -> non_neg_integer().
block_overhead(image) ->
    ?IMAGE_TOKEN_ESTIMATE;
block_overhead(image_url) ->
    ?IMAGE_TOKEN_ESTIMATE;
block_overhead(input_audio) ->
    ?AUDIO_TOKEN_ESTIMATE;
block_overhead(audio) ->
    ?AUDIO_TOKEN_ESTIMATE;
block_overhead(video) ->
    ?VIDEO_TOKEN_ESTIMATE;
block_overhead(_Type) ->
    0.

-spec estimate_map_values(map()) -> non_neg_integer().
estimate_map_values(Map) ->
    lists:sum([
        estimate_term(Value)
        || Value <- maps:values(Map)
    ]).

-spec bytes_to_tokens(non_neg_integer()) -> pos_integer().
bytes_to_tokens(0) ->
    0;
bytes_to_tokens(Bytes) ->
    (Bytes + ?TEXT_BYTES_PER_TOKEN - 1) div ?TEXT_BYTES_PER_TOKEN.

-spec validate_budget(map()) ->
    {ok, pos_integer(), non_neg_integer(), non_neg_integer()} |
    {error, invalid_budget}.
validate_budget(Budget) ->
    case {
        maps:get(context_window_tokens, Budget, undefined),
        maps:get(max_output_tokens, Budget, undefined),
        maps:get(safety_margin_tokens, Budget, undefined)
    } of
        {ContextWindow, MaxOutput, SafetyMargin}
                when is_integer(ContextWindow),
                     ContextWindow > 0,
                     is_integer(MaxOutput),
                     MaxOutput >= 0,
                     is_integer(SafetyMargin),
                     SafetyMargin >= 0,
                     MaxOutput + SafetyMargin < ContextWindow ->
            {ok, ContextWindow, MaxOutput, SafetyMargin};
        _Other ->
            {error, invalid_budget}
    end.
