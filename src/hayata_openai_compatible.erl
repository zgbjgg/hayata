-module(hayata_openai_compatible).

-behaviour(hayata_llm_adapter).

-export([
    capabilities/1,
    generate/2,
    generate_stream/3
]).

-ifdef(TEST).
-export([
    prepare_payload/1,
    normalize_response/1,
    parse_sse_chunk/2,
    validate_config/1,
    apply_chat_chunk/3,
    new_stream_state/0,
    complete_stream/2,
    finalize_stream/1
]).
-endif.

-ifdef(OTP_RELEASE).
-define(OTP_VERSION, ?OTP_RELEASE).
-else.
-define(OTP_VERSION, 0).
-endif.

-define(DEFAULT_BASE_URL, <<"http://localhost:8000/v1">>).
-define(DEFAULT_PATH, <<"/chat/completions">>).
-define(DEFAULT_TIMEOUT, 30000).

%% @doc Returns the capabilities implemented by the OpenAI-compatible adapter.

-spec capabilities(map()) ->
    {ok, hayata_llm_adapter:capabilities()} |
    {error, hayata_llm_adapter:normalized_error()}.
capabilities(_Config) ->
    {ok, #{
        features => #{
            tool_calling => true,
            structured_output => false,
            streaming => true,
            embeddings => false
        },
        modalities => #{input => [text], output => [text]}
    }}.

%% @doc Generates one response using the Chat Completions-compatible endpoint.

-spec generate(map(), map()) ->
    {ok, hayata_llm_adapter:response()} |
    {error, hayata_llm_adapter:normalized_error()}.
generate(Request, Config) ->
    case validate_config(Config) of
        ok ->
            case prepare_payload(Request) of
                {ok, Payload} -> send_request(Payload, Config);
                {error, _} -> {error, hayata_llm_error:new(invalid_request)}
            end;
        {error, _} -> {error, hayata_llm_error:new(invalid_request)}
    end.

%% @doc Generates a response and emits normalized streaming events.

-spec generate_stream(map(), map(), hayata_llm_adapter:consumer()) ->
    {ok, hayata_llm_adapter:response()} |
    {error, hayata_llm_adapter:normalized_error()}.
generate_stream(Request, Config, Consumer) when is_function(Consumer, 1) ->
    case validate_config(Config) of
        ok ->
            case prepare_payload(Request) of
                {ok, Payload} ->
                    send_stream_request(Payload#{<<"stream">> => true}, Config, Consumer);
                {error, _} -> {error, hayata_llm_error:new(invalid_request)}
            end;
        {error, _} -> {error, hayata_llm_error:new(invalid_request)}
    end;
generate_stream(_Request, _Config, _Consumer) ->
    {error, hayata_llm_error:new(invalid_request)}.


-spec validate_config(map()) -> ok | {error, term()}.
validate_config(Config) when is_map(Config) ->
    Base = maps:get(base_url, Config, ?DEFAULT_BASE_URL),
    Path = maps:get(chat_completions_path, Config, ?DEFAULT_PATH),
    Timeout = maps:get(timeout, Config, ?DEFAULT_TIMEOUT),
    ConnectTimeout = maps:get(connect_timeout, Config, Timeout),
    ApiKey = maps:get(api_key, Config, undefined),
    Headers = maps:get(headers, Config, #{}),
    case is_binary(Base) andalso byte_size(Base) > 0 andalso
         is_binary(Path) andalso byte_size(Path) > 0 andalso
         is_integer(Timeout) andalso Timeout > 0 andalso
         is_integer(ConnectTimeout) andalso ConnectTimeout > 0 andalso
         (ApiKey =:= undefined orelse
            (is_binary(ApiKey) andalso byte_size(ApiKey) > 0)) andalso
         valid_headers(Headers) of
        true -> ok;
        false -> {error, invalid_provider_config}
    end;
validate_config(_) -> {error, invalid_provider_config}.


-spec valid_headers(term()) -> boolean().
valid_headers(Headers) when is_map(Headers) ->
    lists:all(fun({K, V}) -> valid_header(K, V) end, maps:to_list(Headers));
valid_headers(Headers) when is_list(Headers) ->
    try lists:all(fun
        ({K, V}) -> valid_header(K, V);
        (_) -> false
    end, Headers) catch _:_ -> false end;
valid_headers(_) -> false.


-spec valid_header(term(), term()) -> boolean().
valid_header(K, V) ->
    (is_binary(K) orelse is_list(K)) andalso
    (is_binary(V) orelse is_list(V)).

%% @doc Converts a Hayata request into a Chat Completions JSON payload.

-spec prepare_payload(map()) -> {ok, map()} | {error, term()}.
prepare_payload(#{model := Model, messages := Messages} = Request)
        when is_binary(Model), byte_size(Model) > 0, is_list(Messages) ->
    case convert_messages(Messages, []) of
        {ok, ConvertedMessages} ->
            PayloadBase = #{<<"model">> => Model, <<"messages">> => ConvertedMessages},
            Payload0 = copy_generation_options(Request, PayloadBase),
            case convert_tools(maps:get(tools, Request, [])) of
                {ok, []} -> {ok, Payload0};
                {ok, Tools} -> {ok, Payload0#{<<"tools">> => Tools}};
                Error -> Error
            end;
        Error -> Error
    end;
prepare_payload(_) -> {error, invalid_request}.


-spec copy_generation_options(map(), map()) -> map().
copy_generation_options(Request, Payload) ->
    Allowed = [temperature, top_p, n, stop, max_tokens, max_completion_tokens,
               presence_penalty, frequency_penalty, seed, user, response_format,
               tool_choice, parallel_tool_calls],
    lists:foldl(fun(Key, Acc) ->
        case maps:find(Key, Request) of
            {ok, Value} -> maps:put(atom_to_binary(Key, utf8), Value, Acc);
            error -> Acc
        end
    end, Payload, Allowed).


-spec convert_messages(list(), list()) -> {ok, list()} | {error, term()}.
convert_messages([], Acc) -> {ok, lists:reverse(Acc)};
convert_messages([Message | Rest], Acc) ->
    case convert_message(Message) of
        {ok, Converted} -> convert_messages(Rest, lists:reverse(Converted) ++ Acc);
        Error -> Error
    end.


-spec convert_message(map()) -> {ok, [map()]} | {error, term()}.
convert_message(#{role := assistant, content := Content, tool_calls := Calls})
        when is_list(Content), is_list(Calls) ->
    case convert_content(Content) of
        {ok, Text} ->
            case convert_assistant_calls(Calls, []) of
                {ok, ConvertedCalls} ->
                    case ConvertedCalls of
                        [] -> {ok, [#{<<"role">> => <<"assistant">>, <<"content">> => Text}]};
                        _ -> {ok, [#{<<"role">> => <<"assistant">>,
                                     <<"content">> => case Text of <<>> -> null; _ -> Text end,
                                     <<"tool_calls">> => ConvertedCalls}]}
                    end;
                Error -> Error
            end;
        Error -> Error
    end;
convert_message(#{role := tool, tool_call_id := CallId, content := Content})
        when is_binary(CallId), byte_size(CallId) > 0, is_list(Content) ->
    case convert_content(Content) of
        {ok, Text} -> {ok, [#{<<"role">> => <<"tool">>,
                              <<"tool_call_id">> => CallId,
                              <<"content">> => Text}]};
        Error -> Error
    end;
convert_message(#{role := Role, content := Content})
        when is_atom(Role), is_list(Content) ->
    case lists:member(Role, [system, developer, user, assistant]) of
        true ->
            case convert_content(Content) of
                {ok, Text} -> {ok, [#{<<"role">> => atom_to_binary(Role, utf8),
                                      <<"content">> => Text}]};
                Error -> Error
            end;
        false -> {error, unsupported_role}
    end;
convert_message(_) -> {error, invalid_message}.


-spec convert_content(list()) -> {ok, binary()} | {error, term()}.
convert_content(Content) -> convert_content(Content, []).
convert_content([], Acc) -> {ok, iolist_to_binary(lists:reverse(Acc))};
convert_content([#{type := text, text := Text} | Rest], Acc) when is_binary(Text) ->
    convert_content(Rest, [Text | Acc]);
convert_content(_, _) -> {error, unsupported_content}.


-spec convert_tools(term()) -> {ok, [map()]} | {error, term()}.
convert_tools(Tools) when is_list(Tools) -> convert_tools(Tools, []);
convert_tools(_) -> {error, invalid_tools}.
convert_tools([], Acc) -> {ok, lists:reverse(Acc)};
convert_tools([#{name := Name, description := Description, parameters := Parameters} | Rest], Acc)
        when is_binary(Name), byte_size(Name) > 0,
             is_binary(Description), is_map(Parameters) ->
    case schema_to_json(Parameters) of
        {ok, Schema} ->
            Tool = #{<<"type">> => <<"function">>,
                     <<"function">> => #{<<"name">> => Name,
                                         <<"description">> => Description,
                                         <<"parameters">> => Schema}},
            convert_tools(Rest, [Tool | Acc]);
        Error -> Error
    end;
convert_tools(_, _) -> {error, invalid_tool_definition}.


-spec schema_to_json(map()) -> {ok, map()} | {error, term()}.
schema_to_json(Map) -> schema_to_json(maps:to_list(Map), #{}).
schema_to_json([], Acc) -> {ok, Acc};
schema_to_json([{K, V} | Rest], Acc) ->
    case schema_value(K, V) of
        {ok, Key, Value} -> schema_to_json(Rest, maps:put(Key, Value, Acc));
        Error -> Error
    end.

schema_value(type, V) when is_atom(V) -> {ok, <<"type">>, atom_to_binary(V, utf8)};
schema_value(type, V) when is_binary(V) -> {ok, <<"type">>, V};
schema_value(properties, V) when is_map(V) ->
    case schema_properties(maps:to_list(V), #{}) of
        {ok, P} -> {ok, <<"properties">>, P};
        Error -> Error
    end;
schema_value(required, V) when is_list(V) ->
    case names_to_binary(V, []) of
        {ok, Names} -> {ok, <<"required">>, Names};
        Error -> Error
    end;
schema_value(additionalProperties, V) when is_boolean(V) ->
    {ok, <<"additionalProperties">>, V};
schema_value(enum, V) when is_list(V) -> {ok, <<"enum">>, V};
schema_value(description, V) when is_binary(V) -> {ok, <<"description">>, V};
schema_value(minimum, V) when is_number(V) -> {ok, <<"minimum">>, V};
schema_value(maximum, V) when is_number(V) -> {ok, <<"maximum">>, V};
schema_value(minLength, V) when is_integer(V) -> {ok, <<"minLength">>, V};
schema_value(maxLength, V) when is_integer(V) -> {ok, <<"maxLength">>, V};
schema_value(items, V) when is_map(V) ->
    case schema_to_json(V) of
        {ok, I} -> {ok, <<"items">>, I};
        Error -> Error
    end;
schema_value(_, _) -> {error, invalid_tool_schema}.


-spec schema_properties(list(), map()) -> {ok, map()} | {error, term()}.
schema_properties([], Acc) -> {ok, Acc};
schema_properties([{Name, Schema} | Rest], Acc)
        when is_atom(Name); is_binary(Name) ->
    case schema_to_json(Schema) of
        {ok, Converted} -> schema_properties(Rest, maps:put(name_binary(Name), Converted, Acc));
        Error -> Error
    end;
schema_properties(_, _) -> {error, invalid_tool_schema}.


-spec names_to_binary(list(), list()) -> {ok, list()} | {error, term()}.
names_to_binary([], Acc) -> {ok, lists:reverse(Acc)};
names_to_binary([Name | Rest], Acc) when is_atom(Name); is_binary(Name) ->
    names_to_binary(Rest, [name_binary(Name) | Acc]);
names_to_binary(_, _) -> {error, invalid_tool_schema}.


-spec name_binary(atom() | binary()) -> binary().
name_binary(Name) when is_atom(Name) -> atom_to_binary(Name, utf8);
name_binary(Name) -> Name.


-spec convert_assistant_calls(list(), list()) -> {ok, list()} | {error, term()}.
convert_assistant_calls([], Acc) -> {ok, lists:reverse(Acc)};
convert_assistant_calls([#{id := Id, name := Name, arguments := Args} | Rest], Acc)
        when is_binary(Id), byte_size(Id) > 0,
             is_binary(Name), byte_size(Name) > 0, is_map(Args) ->
    case encode_json(Args) of
        {ok, Encoded} ->
            Call = #{<<"id">> => Id, <<"type">> => <<"function">>,
                     <<"function">> => #{<<"name">> => Name, <<"arguments">> => Encoded}},
            convert_assistant_calls(Rest, [Call | Acc]);
        Error -> Error
    end;
convert_assistant_calls(_, _) -> {error, invalid_tool_call}.


-spec encode_json(map()) -> {ok, binary()} | {error, term()}.
encode_json(Map) ->
    try json:encode(json_keys(Map)) of
        Bin when is_binary(Bin) -> {ok, Bin};
        Io -> {ok, iolist_to_binary(Io)}
    catch
        _:_ -> {error, invalid_tool_arguments}
    end.


-spec json_keys(map()) -> map().
json_keys(Map) -> maps:from_list([{name_binary(K), json_value(V)} || {K, V} <- maps:to_list(Map)]).


-spec json_value(term()) -> term().
json_value(V) when is_map(V) -> json_keys(V);
json_value(V) when is_list(V) -> [json_value(I) || I <- V];
json_value(V) -> V.


-spec send_request(map(), map()) ->
    {ok, hayata_llm_adapter:response()} |
    {error, hayata_llm_adapter:normalized_error()}.
send_request(Payload, Config) ->
    Body = encode_payload(Payload),
    Request = request_tuple(Config, Body, "application/json"),
    Options = [{body_format, binary}],
    case httpc:request(post, Request, http_options(Config), Options) of
        {ok, {{_, Status, _}, _Headers, ResponseBody}}
                when Status >= 200, Status < 300 ->
            decode_response(ResponseBody);
        {ok, {{_, Status, _}, Headers, ResponseBody}} ->
            normalize_http_error(Status, Headers, ResponseBody);
        {error, timeout} -> {error, hayata_llm_error:new(timeout)};
        {error, Reason} -> {error, hayata_llm_error:from_transport(Reason)}
    end.


-spec request_tuple(map(), binary(), string()) -> tuple().
request_tuple(Config, Body, Accept) ->
    Url = endpoint_url(Config),
    Headers0 = normalize_headers(maps:get(headers, Config, #{})),
    LowerNames = [string:lowercase(Name) || {Name, _} <- Headers0],
    Headers1 = maybe_default_header("accept", Accept, LowerNames, Headers0),
    Headers2 = maybe_default_header("content-type", "application/json",
                                    [string:lowercase(Name) || {Name, _} <- Headers1], Headers1),
    HasAuthorization = lists:member(
        "authorization",
        [string:lowercase(Name) || {Name, _} <- Headers2]
    ),
    Headers = case {maps:get(api_key, Config, undefined), HasAuthorization} of
        {Key, false} when is_binary(Key), byte_size(Key) > 0 ->
            [{"authorization", "Bearer " ++ binary_to_list(Key)} | Headers2];
        _ -> Headers2
    end,
    {Url, Headers, "application/json", Body}.


-spec maybe_default_header(string(), string(), list(), list()) -> list().
maybe_default_header(Name, Value, ExistingNames, Existing) ->
    case lists:member(Name, ExistingNames) of
        true -> Existing;
        false -> [{Name, Value} | Existing]
    end.


-spec endpoint_url(map()) -> string().
endpoint_url(Config) ->
    Base = strip_trailing_slash(maps:get(base_url, Config, ?DEFAULT_BASE_URL)),
    Path0 = maps:get(chat_completions_path, Config, ?DEFAULT_PATH),
    Path = case Path0 of
        <<"/", _/binary>> -> Path0;
        _ -> <<"/", Path0/binary>>
    end,
    binary_to_list(<<Base/binary, Path/binary>>).


-spec strip_trailing_slash(binary()) -> binary().
strip_trailing_slash(<<>>) -> <<>>;
strip_trailing_slash(Bin) ->
    case binary:last(Bin) of
        $/ -> strip_trailing_slash(binary:part(Bin, 0, byte_size(Bin) - 1));
        _ -> Bin
    end.


-spec normalize_headers(map() | list()) -> list().
normalize_headers(Headers) when is_map(Headers) ->
    [{header_string(K), header_string(V)} || {K, V} <- maps:to_list(Headers)];
normalize_headers(Headers) ->
    [{header_string(K), header_string(V)} || {K, V} <- Headers].

-spec header_string(binary() | list()) -> string().
header_string(B) when is_binary(B) -> binary_to_list(B);
header_string(L) -> L.


-spec http_options(map()) -> list().
http_options(Config) ->
    Timeout = maps:get(timeout, Config, ?DEFAULT_TIMEOUT),
    ConnectTimeout = maps:get(connect_timeout, Config, Timeout),
    [
        {timeout, Timeout},
        {connect_timeout, ConnectTimeout}
    ] ++ ssl_options().


-spec ssl_options() -> list().
-if(?OTP_VERSION >= 25).
ssl_options() ->
    [
        {ssl, [
            {verify, verify_peer},
            {cacerts, public_key:cacerts_get()}
        ]}
    ].
-else.
ssl_options() ->
    [].
-endif.

-spec encode_payload(map()) -> binary().
encode_payload(Payload) ->
    iolist_to_binary(json:encode(Payload)).


-spec decode_response(binary()) ->
    {ok, hayata_llm_adapter:response()} |
    {error, hayata_llm_adapter:normalized_error()}.
decode_response(Body) ->
    try json:decode(Body) of
        Decoded when is_map(Decoded) -> normalize_response(Decoded);
        _ -> {error, hayata_llm_error:new(invalid_response)}
    catch
        _:_ -> {error, hayata_llm_error:new(invalid_response)}
    end.

%% @doc Normalizes a Chat Completions response into Hayata's response contract.
-spec normalize_response(map()) ->
    {ok, hayata_llm_adapter:response()} |
    {error, hayata_llm_adapter:normalized_error()}.
normalize_response(#{<<"choices">> := [Choice | _]} = Response) when is_map(Choice) ->
    case maps:get(<<"message">>, Choice, undefined) of
        Message when is_map(Message) ->
            Content0 = maps:get(<<"content">>, Message, null),
            Content = case Content0 of
                null -> [];
                Text when is_binary(Text) -> [#{type => text, text => Text}];
                _ -> invalid
            end,
            case {Content, normalize_tool_calls(maps:get(<<"tool_calls">>, Message, []), [])} of
                {invalid, _} -> {error, hayata_llm_error:new(invalid_response)};
                {_, {error, _}} -> {error, hayata_llm_error:new(invalid_response)};
                {_, {ok, []}} ->
                    case finish_reason(maps:get(<<"finish_reason">>, Choice, undefined)) of
                        {ok, Finish} ->
                            {ok, response_map(Content, [], Finish, Response)};
                        error -> {error, hayata_llm_error:new(invalid_response)}
                    end;
                {_, {ok, Calls}} ->
                    case finish_reason(maps:get(<<"finish_reason">>, Choice, undefined)) of
                        {ok, tool_calls} ->
            {ok, response_map(Content, Calls, tool_calls, Response)};
                        {ok, _} -> {error, hayata_llm_error:new(invalid_response)};
                        error -> {error, hayata_llm_error:new(invalid_response)}
                    end
            end;
        _ -> {error, hayata_llm_error:new(invalid_response)}
    end;
normalize_response(_) -> {error, hayata_llm_error:new(invalid_response)}.


-spec response_map(list(), list(), atom(), map()) -> map().
response_map(Content, Calls, Finish, ProviderResponse) ->
    Message0 = #{role => assistant, content => Content},
    Message = case Calls of
        [] -> Message0;
        _ -> Message0#{tool_calls => Calls}
    end,
    Base = #{message => Message, finish_reason => Finish},
    case maps:get(<<"id">>, ProviderResponse, undefined) of
        Id when is_binary(Id), byte_size(Id) > 0 -> Base#{id => Id};
        _ -> Base
    end.


-spec normalize_tool_calls(term(), list()) -> {ok, list()} | {error, term()}.
normalize_tool_calls(Calls, Acc) when is_list(Calls) -> normalize_tool_calls_list(Calls, Acc);
normalize_tool_calls(_, _) -> {error, invalid_tool_calls}.


-spec normalize_tool_calls_list(list(), list()) -> {ok, list()} | {error, term()}.
normalize_tool_calls_list([], Acc) ->
    {ok, lists:reverse(Acc)};
normalize_tool_calls_list([Call | Rest], Acc) when is_map(Call) ->
    Id = maps:get(<<"id">>, Call, undefined),
    case maps:get(<<"function">>, Call, undefined) of
        Function when is_map(Function) ->
            Name = maps:get(<<"name">>, Function, undefined),
            Args0 = maps:get(<<"arguments">>, Function, undefined),
            case decode_arguments(Args0) of
                {ok, Args} when is_binary(Id), byte_size(Id) > 0,
                                is_binary(Name), byte_size(Name) > 0 ->
                    normalize_tool_calls_list(
                        Rest,
                        [#{id => Id, name => Name, arguments => Args} | Acc]
                    );
                _ ->
                    {error, invalid_tool_call}
            end;
        _ ->
            {error, invalid_tool_call}
    end;
normalize_tool_calls_list(_, _) ->
    {error, invalid_tool_call}.


-spec decode_arguments(term()) -> {ok, map()} | {error, term()}.
decode_arguments(Bin) when is_binary(Bin) ->
    try json:decode(Bin) of
        Map when is_map(Map) ->
            {ok, Map};
        _ ->
            {error, invalid_arguments}
    catch
        _:_ ->
            {error, invalid_arguments}
    end;
decode_arguments(_) -> {error, invalid_arguments}.


-spec finish_reason(term()) -> {ok, atom()} | error.
finish_reason(<<"stop">>) -> {ok, stop};
finish_reason(<<"length">>) -> {ok, length};
finish_reason(<<"tool_calls">>) -> {ok, tool_calls};
finish_reason(<<"content_filter">>) -> {ok, content_filter};
finish_reason(_) -> error.


-spec normalize_http_error(integer(), list(), binary()) ->
    {error, hayata_llm_adapter:normalized_error()}.
normalize_http_error(Status, Headers, Body) ->
    _SafeError = safe_error_body(Body),
    {error, hayata_llm_error:from_http(Status, Headers, undefined)}.

-spec safe_error_body(binary()) -> undefined | map().
safe_error_body(Body) ->
    try json:decode(Body) of
        Map when is_map(Map) ->
            %% Only preserve stable machine-readable error code/type; omit provider message/body.
            Error = maps:get(<<"error">>, Map, #{}),
            case is_map(Error) of
                true -> maps:with([<<"code">>, <<"type">>], Error);
                false -> undefined
            end;
        _ -> undefined
    catch
        _:_ ->
            undefined
    end.

%% Streaming HTTP uses the same request and response contract as generate/2.
-spec send_stream_request(map(), map(), hayata_llm_adapter:consumer()) ->
    {ok, hayata_llm_adapter:response()} |
    {error, hayata_llm_adapter:normalized_error()}.
send_stream_request(Payload, Config, Consumer) ->
    Body = encode_payload(Payload),
    Request = request_tuple(Config, Body, "text/event-stream"),
    Options = [{sync, false}, {stream, {self, once}}, {body_format, binary}],
    case httpc:request(post, Request, http_options(Config), Options) of
        {ok, RequestId} ->
            Timeout = maps:get(timeout, Config, ?DEFAULT_TIMEOUT),
            Parser = #{buffer => <<>>, data => []},
            receive_stream_start(RequestId, Timeout, Consumer, Parser, new_stream_state());
        {error, timeout} -> {error, hayata_llm_error:new(timeout)};
        {error, Reason} -> {error, hayata_llm_error:from_transport(Reason)}
    end.


-spec new_stream_state() -> map().
new_stream_state() -> #{generation_id => undefined, id => undefined,
    content => [], tool_calls => #{}, finish_reason => undefined,
    terminal => false, started => false}.


-spec receive_stream_start(term(), integer(), fun(), map(), map()) -> tuple().
receive_stream_start(RequestId, Timeout, Consumer, Parser, State) ->
    receive
        {http, {RequestId, stream_start, Headers, HandlerPid}} ->
            case stream_status(Headers) of
                ok ->
                    httpc:stream_next(HandlerPid),
                    receive_stream_data(RequestId, HandlerPid, Timeout, Consumer, Parser, State);
                {error, Error} ->
                    httpc:cancel_request(RequestId),
                    {error, Error}
            end;
        {http, {RequestId, {{_, Status, _}, Headers, Body}}} ->
            normalize_http_error(Status, Headers, Body);
        {http, {RequestId, {error, timeout}}} -> {error, hayata_llm_error:new(timeout)};
        {http, {RequestId, {error, Reason}}} -> {error, hayata_llm_error:from_transport(Reason)}
    after Timeout -> httpc:cancel_request(RequestId), {error, hayata_llm_error:new(timeout)}
    end.


-spec stream_status(list()) -> ok | {error, map()}.
stream_status(Headers) ->
    Value = find_header("content-type", Headers),
    case Value of
        undefined -> {error, hayata_llm_error:new(invalid_response)};
        HeaderValue ->
            HeaderString = header_string(HeaderValue),
            case string:find(string:lowercase(HeaderString), "text/event-stream") of
                nomatch -> {error, hayata_llm_error:new(invalid_response)};
                _ -> ok
            end
    end.


-spec find_header(string(), list()) -> term().
find_header(_Name, []) -> undefined;
find_header(Name, [{Key, Value} | Rest]) ->
    case string:lowercase(header_string(Key)) of
        Name -> Value;
        _ -> find_header(Name, Rest)
    end;
find_header(Name, [_ | Rest]) -> find_header(Name, Rest).


-spec receive_stream_data(term(), pid(), integer(), fun(), map(), map()) -> tuple().
receive_stream_data(RequestId, HandlerPid, Timeout, Consumer, Parser, State) ->
    receive
        {http, {RequestId, stream, Chunk}} ->
            case parse_sse_chunk(Chunk, Parser) of
                {ok, Events, NextParser} ->
                    case process_stream_events(Events, Consumer, State) of
                        {ok, NextState} ->
                            httpc:stream_next(HandlerPid),
                            receive_stream_data(
                                RequestId,
                                HandlerPid,
                                Timeout,
                                Consumer,
                                NextParser,
                                NextState
                            );
                        {error, Error} ->
                            httpc:cancel_request(RequestId),
                            {error, Error}
                    end;
                {error, _} ->
                    httpc:cancel_request(RequestId),
                    {error, hayata_llm_error:new(invalid_response)}
            end;
        {http, {RequestId, stream_end, _Headers}} ->
            IsComplete = maps:get(terminal, State) andalso
                maps:get(buffer, Parser, <<>>) =:= <<>> andalso
                maps:get(data, Parser, []) =:= [],
            case IsComplete of
                true -> finalize_stream(State);
                false -> {error, hayata_llm_error:new(invalid_response)}
            end;
        {http, {RequestId, {error, timeout}}} ->
            {error, hayata_llm_error:new(timeout)};
        {http, {RequestId, {error, Reason}}} ->
            {error, hayata_llm_error:from_transport(Reason)}
    after Timeout ->
        httpc:cancel_request(RequestId),
        {error, hayata_llm_error:new(timeout)}
    end.


-spec parse_sse_chunk(binary(), map()) -> {ok, list(), map()} | {error, term()}.
parse_sse_chunk(Chunk, State) when is_binary(Chunk) ->
    Buffer = <<(maps:get(buffer, State, <<>>))/binary, Chunk/binary>>,
    Lines = binary:split(Buffer, <<"\n">>, [global]),
    {Complete, [Tail]} = lists:split(length(Lines) - 1, Lines),
    parse_sse_lines(Complete, State#{buffer => Tail}, []).

-spec parse_sse_lines(list(), map(), list()) -> {ok, list(), map()} | {error, term()}.
parse_sse_lines([], State, Acc) -> {ok, lists:reverse(Acc), State};
parse_sse_lines([Line0 | Rest], State, Acc) ->
    Line = trim_cr(Line0),
    case Line of
        <<>> ->
            case maps:get(data, State, []) of
                [] -> parse_sse_lines(Rest, State, Acc);
                DataLines ->
                    Data = iolist_to_binary(lists:join(<<"\n">>, lists:reverse(DataLines))),
                    case Data of
                        <<"[DONE]">> ->
                            parse_sse_lines(Rest, State#{data => [], done => true}, [done | Acc]);
                        _ -> parse_sse_lines(Rest, State#{data => []}, [{data, Data} | Acc])
                    end
            end;
        <<$:, _/binary>> -> parse_sse_lines(Rest, State, Acc);
        <<"data:", Value/binary>> ->
            Data = [strip_one_space(Value) | maps:get(data, State, [])],
            parse_sse_lines(Rest, State#{data => Data}, Acc);
        _ -> parse_sse_lines(Rest, State, Acc)
    end.

-spec trim_cr(binary()) -> binary().
trim_cr(B) when byte_size(B) > 0 ->
    case binary:last(B) of
        $\r -> binary:part(B, 0, byte_size(B) - 1);
        _ -> B
    end;
trim_cr(B) -> B.


-spec strip_one_space(binary()) -> binary().
strip_one_space(<<" ", Rest/binary>>) -> Rest;
strip_one_space(B) -> B.


-spec process_stream_events(list(), fun(), map()) -> {ok, map()} | {error, map()}.
process_stream_events([], _Consumer, State) -> {ok, State};
process_stream_events([done | Rest], Consumer, State) ->
    case complete_stream(State, Consumer) of
        {ok, Next} -> process_stream_events(Rest, Consumer, Next);
        Error -> Error
    end;
process_stream_events([{data, Data} | Rest], Consumer, State) ->
    case decode_stream_event(Data, Consumer, State) of
        {ok, Next} -> process_stream_events(Rest, Consumer, Next);
        Error -> Error
    end.


-spec decode_stream_event(binary(), fun(), map()) -> {ok, map()} | {error, map()}.
decode_stream_event(Data, Consumer, State) ->
    try json:decode(Data) of
        Event when is_map(Event) -> apply_chat_chunk(Event, Consumer, State);
        _ -> {error, hayata_llm_error:new(invalid_response)}
    catch
        _:_ -> {error, hayata_llm_error:new(invalid_response)}
    end.


-spec apply_chat_chunk(map(), fun(), map()) -> {ok, map()} | {error, map()}.
apply_chat_chunk(_Event, _Consumer, #{terminal := true}) ->
    {error, hayata_llm_error:new(invalid_response)};
apply_chat_chunk(Event, Consumer, State) ->
    case maps:get(<<"error">>, Event, undefined) of
        ErrorMap when is_map(ErrorMap) ->
            {error, classify_stream_error(ErrorMap)};
        _ ->
            apply_chat_choices(Event, Consumer, State)
    end.


-spec classify_stream_error(map()) -> map().
classify_stream_error(ErrorMap) ->
    Code = maps:get(
        <<"code">>,
        ErrorMap,
        maps:get(<<"type">>, ErrorMap, undefined)
    ),
    case Code of
        <<"rate_limit_exceeded">> -> hayata_llm_error:new(rate_limited);
        <<"rate_limit_error">> -> hayata_llm_error:new(rate_limited);
        <<"server_error">> -> hayata_llm_error:new(provider_error, #{retryable => true});
        <<"temporarily_unavailable">> -> hayata_llm_error:new(provider_error, #{retryable => true});
        <<"timeout">> -> hayata_llm_error:new(timeout);
        <<"invalid_api_key">> -> hayata_llm_error:new(authentication);
        <<"authentication_error">> -> hayata_llm_error:new(authentication);
        <<"invalid_request_error">> -> hayata_llm_error:new(invalid_request);
        _ -> hayata_llm_error:new(provider_error)
    end.


-spec apply_chat_choices(map(), fun(), map()) -> {ok, map()} | {error, map()}.
apply_chat_choices(Event, Consumer, State) ->
    Choices = maps:get(<<"choices">>, Event, []),
    case Choices of
        [] ->
            Id = maps:get(<<"id">>, Event, maps:get(id, State)),
            {ok, State#{id => Id}};
        [Choice | _] when is_map(Choice) ->
            case maps:get(<<"delta">>, Choice, #{}) of
                Delta when is_map(Delta) ->
                    Id0 = maps:get(<<"id">>, Event, maps:get(id, State)),
                    State0 = State#{id => Id0},
                    case stream_generation_id(State0, Id0) of
                        {ok, State1} ->
                            case emit_started(Consumer, State1) of
                                {ok, State2} ->
                                    case apply_delta(Delta, Consumer, State2) of
                                        {ok, State3} ->
                                            case maps:get(<<"finish_reason">>, Choice, null) of
                                                null -> {ok, State3};
                                                Finish0 ->
                                                    case finish_reason(Finish0) of
                                                        {ok, Finish} ->
                                                            {ok, State3#{finish_reason => Finish}};
                                                        error ->
                                                            {error, hayata_llm_error:new(invalid_response)}
                                                    end
                                            end;
                                        Error -> Error
                                    end;
                                Error -> Error
                            end;
                        Error -> Error
                    end;
                _ -> {error, hayata_llm_error:new(invalid_response)}
            end;
        _ -> {error, hayata_llm_error:new(invalid_response)}
    end.


-spec stream_generation_id(map(), term()) -> {ok, map()} | {error, map()}.
stream_generation_id(State, Id) when is_binary(Id), byte_size(Id) > 0 ->
    case maps:get(generation_id, State) of
        undefined -> {ok, State#{generation_id => Id}};
        Id -> {ok, State};
        _ ->
            {error, hayata_llm_error:new(invalid_response, #{reason => inconsistent_generation_id})}
    end;
stream_generation_id(State, _Id) ->
    case maps:get(generation_id, State) of
        undefined -> {ok, State#{generation_id => make_ref()}};
        _ -> {ok, State}
    end.


-spec emit_started(fun(), map()) -> {ok, map()} | {error, map()}.
emit_started(_Consumer, #{started := true} = State) -> {ok, State};
emit_started(Consumer, State) ->
    GenerationId = maps:get(generation_id, State),
    emit_event(Consumer, message_started, GenerationId, #{}, State#{started => true}).


-spec apply_delta(map(), fun(), map()) -> {ok, map()} | {error, map()}.
apply_delta(Delta, Consumer, State) when is_map(Delta) ->
    ToolCalls = maps:get(<<"tool_calls">>, Delta, []),
    case is_list(ToolCalls) of
        false -> {error, hayata_llm_error:new(invalid_response)};
        true ->
            Content = maps:get(<<"content">>, Delta, undefined),
            apply_delta_content(Content, ToolCalls, Consumer, State)
    end;
apply_delta(_Delta, _Consumer, _State) ->
    {error, hayata_llm_error:new(invalid_response)}.


-spec apply_delta_content(term(), list(), fun(), map()) -> {ok, map()} | {error, map()}.
apply_delta_content(Content, ToolCalls, Consumer, State) ->
    case Content of
        Text when is_binary(Text), byte_size(Text) > 0 ->
            GenerationId = maps:get(generation_id, State),
            case emit_event(Consumer, content_delta, GenerationId, #{text => Text}, State) of
                {ok, S1} ->
                    NextContent = [Text | maps:get(content, S1)],
                    NextState = S1#{content => NextContent},
                    case apply_delta_tool_calls(ToolCalls, Consumer, NextState) of
                        {ok, S2} -> {ok, S2};
                        Error -> Error
                    end;
                Error -> Error
            end;
        undefined -> apply_delta_tool_calls(ToolCalls, Consumer, State);
        null -> apply_delta_tool_calls(ToolCalls, Consumer, State);
        <<>> -> apply_delta_tool_calls(ToolCalls, Consumer, State);
        _ -> {error, hayata_llm_error:new(invalid_response)}
    end.


-spec apply_delta_tool_calls(list(), fun(), map()) -> {ok, map()} | {error, map()}.
apply_delta_tool_calls([], _Consumer, State) -> {ok, State};
apply_delta_tool_calls([Call | Rest], Consumer, State) when is_map(Call) ->
    Index = maps:get(<<"index">>, Call, 0),
    case is_integer(Index) andalso Index >= 0 of
        false -> {error, hayata_llm_error:new(invalid_response)};
        true -> apply_delta_tool_call(Call, Rest, Index, Consumer, State)
    end;
apply_delta_tool_calls(_, _, _) -> {error, hayata_llm_error:new(invalid_response)}.


-spec apply_delta_tool_call(map(), list(), non_neg_integer(), fun(), map()) ->
    {ok, map()} | {error, map()}.
apply_delta_tool_call(Call, Rest, Index, Consumer, State) ->
    Existing = maps:get(
        Index,
        maps:get(tool_calls, State),
        #{id => <<>>, name => <<>>, arguments => <<>>}
    ),
    case maps:get(<<"function">>, Call, #{}) of
        Function when is_map(Function) ->
            apply_delta_tool_call_function(Call, Rest, Index, Function, Existing, Consumer, State);
        _ -> {error, hayata_llm_error:new(invalid_response)}
    end.


-spec apply_delta_tool_call_function(
    map(),
    list(),
    non_neg_integer(),
    map(),
    map(),
    fun(),
    map()
) -> {ok, map()} | {error, map()}.
apply_delta_tool_call_function(Call, Rest, Index, Function, Existing, Consumer, State) ->
    Id = case maps:get(<<"id">>, Call, undefined) of
        undefined -> maps:get(id, Existing);
        V when is_binary(V) -> V;
        _ -> invalid
    end,
    Name = case maps:get(<<"name">>, Function, undefined) of
        undefined -> maps:get(name, Existing);
        V2 when is_binary(V2) -> V2;
        _ -> invalid
    end,
    Args = case maps:get(<<"arguments">>, Function, undefined) of
        undefined -> <<>>;
        V3 when is_binary(V3) -> V3;
        _ -> invalid
    end,
    case Id =:= invalid orelse Name =:= invalid orelse Args =:= invalid of
        true -> {error, hayata_llm_error:new(invalid_response)};
        false ->
            ExistingArguments = maps:get(arguments, Existing),
            NextArguments = <<ExistingArguments/binary, Args/binary>>,
            NextCall = Existing#{
                id => Id,
                name => Name,
                arguments => NextArguments
            },
            Calls = maps:put(Index, NextCall, maps:get(tool_calls, State)),
            GenerationId = maps:get(generation_id, State),
            Data = #{index => Index, id => Id, name => Name, arguments => Args},
            case emit_event(Consumer, tool_call_delta, GenerationId, Data, State) of
                {ok, S1} -> apply_delta_tool_calls(Rest, Consumer, S1#{tool_calls => Calls});
                Error -> Error
            end
    end.


-spec emit_event(fun(), atom(), term(), map(), map()) -> {ok, map()} | {error, map()}.
emit_event(Consumer, Type, GenerationId, Data, State) ->
    Event = #{type => Type, generation_id => GenerationId, data => Data},
    try Consumer(Event) of
        ok -> {ok, State};
        {error, Reason} ->
            {error, hayata_llm_error:new(cancelled, #{reason => Reason})};
        _ ->
            {error, hayata_llm_error:new(invalid_response)}
    catch
        _:_ -> {error, hayata_llm_error:new(cancelled)}
    end.


-spec complete_stream(map(), fun()) -> {ok, map()} | {error, map()}.
complete_stream(#{terminal := true} = State, _Consumer) -> {ok, State};
complete_stream(State, Consumer) ->
    case maps:get(finish_reason, State) of
        undefined -> {error, hayata_llm_error:new(invalid_response)};
        Finish -> finalize_events(State, Consumer, Finish)
    end.

-spec finalize_events(map(), fun(), atom()) -> {ok, map()} | {error, map()}.
finalize_events(State, Consumer, Finish) ->
    case finalize_tool_calls(maps:get(tool_calls, State), []) of
        {ok, Calls} ->
            Gen = maps:get(generation_id, State),
            Response = response_map(stream_content(State), Calls,
                case Calls of [] -> Finish; _ -> tool_calls end,
                #{<<"id">> => maps:get(id, State, undefined)}),
            case emit_completed_tool_calls(Calls, Consumer, Gen, State) of
                {ok, S0} ->
                    Message = maps:get(message, Response),
                    case emit_event(
                        Consumer,
                        message_completed,
                        Gen,
                        #{message => Message},
                        S0
                    ) of
                        {ok, S1} ->
                            case emit_event(
                                Consumer,
                                generation_completed,
                                Gen,
                                #{response => Response},
                                S1
                            ) of
                                {ok, S2} -> {ok, S2#{terminal => true, response => Response}};
                                Error -> Error
                            end;
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.


-spec emit_completed_tool_calls(list(), fun(), term(), map()) -> {ok, map()} | {error, map()}.
emit_completed_tool_calls([], _Consumer, _GenerationId, State) -> {ok, State};
emit_completed_tool_calls([Call | Rest], Consumer, GenerationId, State) ->
    case emit_event(Consumer, tool_call_completed, GenerationId, Call, State) of
        {ok, NextState} -> emit_completed_tool_calls(Rest, Consumer, GenerationId, NextState);
        Error -> Error
    end.


-spec finalize_tool_calls(map(), list()) -> {ok, list()} | {error, map()}.
finalize_tool_calls(ToolMap, _Acc) when map_size(ToolMap) =:= 0 -> {ok, []};
finalize_tool_calls(ToolMap, _Acc) ->
    finalize_tool_calls_sorted(lists:keysort(1, maps:to_list(ToolMap)), []).


-spec finalize_tool_calls_sorted(list(), list()) -> {ok, list()} | {error, map()}.
finalize_tool_calls_sorted([], Acc) -> {ok, lists:reverse(Acc)};
finalize_tool_calls_sorted([{_Index, #{id := Id, name := Name, arguments := Args}} | Rest], Acc)
        when is_binary(Id), byte_size(Id) > 0,
             is_binary(Name), byte_size(Name) > 0 ->
    case decode_arguments(Args) of
        {ok, Arguments} ->
            Call = #{id => Id, name => Name, arguments => Arguments},
            finalize_tool_calls_sorted(Rest, [Call | Acc]);
        _ -> {error, hayata_llm_error:new(invalid_response)}
    end;
finalize_tool_calls_sorted(_, _) -> {error, hayata_llm_error:new(invalid_response)}.


-spec stream_content(map()) -> list().
stream_content(State) ->
    Text = iolist_to_binary(lists:reverse(maps:get(content, State))),
    case Text of
        <<>> -> [];
        _ -> [#{type => text, text => Text}]
    end.


-spec finalize_stream(map()) ->
    {ok, hayata_llm_adapter:response()} |
    {error, hayata_llm_adapter:normalized_error()}.
finalize_stream(#{terminal := true, response := Response}) -> {ok, Response};
finalize_stream(_) -> {error, hayata_llm_error:new(invalid_response)}.
