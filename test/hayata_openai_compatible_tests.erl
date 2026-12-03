-module(hayata_openai_compatible_tests).

-include_lib("eunit/include/eunit.hrl").

capabilities_are_truthful_test() ->
    {ok, Caps} = hayata_openai_compatible:capabilities(#{}),
    Features = maps:get(features, Caps),
    ?assertEqual(true, maps:get(tool_calling, Features)),
    ?assertEqual(true, maps:get(streaming, Features)),
    ?assertEqual(false, maps:get(embeddings, Features)).

local_provider_does_not_require_api_key_test() ->
    ?assertEqual(ok, hayata_openai_compatible:validate_config(#{
        base_url => <<"http://localhost:1234/v1">>
    })).

empty_api_key_is_rejected_test() ->
    ?assertMatch({error, _}, hayata_openai_compatible:validate_config(#{api_key => <<>>})).

invalid_timeout_is_rejected_test() ->
    ?assertMatch({error, _}, hayata_openai_compatible:validate_config(#{timeout => 0})).

request_uses_chat_completions_messages_test() ->
    Request = #{model => <<"test-model">>, messages => [#{
        role => user,
        content => [#{type => text, text => <<"Hola">>}]
    }]},
    {ok, Payload} = hayata_openai_compatible:prepare_payload(Request),
    ?assertEqual(<<"test-model">>, maps:get(<<"model">>, Payload)),
    ?assertEqual([#{<<"role">> => <<"user">>, <<"content">> => <<"Hola">>}],
                 maps:get(<<"messages">>, Payload)),
    ?assertEqual(false, maps:is_key(<<"input">>, Payload)).

no_empty_tools_property_test() ->
    Request = #{model => <<"m">>, messages => [], tools => []},
    {ok, Payload} = hayata_openai_compatible:prepare_payload(Request),
    ?assertEqual(false, maps:is_key(<<"tools">>, Payload)).

tool_definition_is_converted_to_chat_completions_shape_test() ->
    Tool = #{name => <<"lookup">>, description => <<"Lookup">>,
        parameters => #{type => object, properties => #{city => #{type => string}}, required => [city]},
        handler => fun(_) -> ok end},
    {ok, Payload} = hayata_openai_compatible:prepare_payload(#{
        model => <<"m">>, messages => [], tools => [Tool]
    }),
    [Converted] = maps:get(<<"tools">>, Payload),
    ?assertEqual(<<"function">>, maps:get(<<"type">>, Converted)),
    Function = maps:get(<<"function">>, Converted),
    ?assertEqual(<<"lookup">>, maps:get(<<"name">>, Function)),
    ?assertEqual(false, maps:is_key(<<"handler">>, Converted)).

assistant_tool_history_preserves_call_id_test() ->
    Request = #{model => <<"m">>, messages => [
        #{role => assistant, content => [], tool_calls => [#{
            id => <<"call-1">>, name => <<"lookup">>, arguments => #{city => <<"Puebla">>}
        }]},
        #{role => tool, tool_call_id => <<"call-1">>, content => [#{type => text, text => <<"22 C">>}]}
    ]},
    {ok, Payload} = hayata_openai_compatible:prepare_payload(Request),
    [Assistant, ToolResult] = maps:get(<<"messages">>, Payload),
    [Call] = maps:get(<<"tool_calls">>, Assistant),
    ?assertEqual(<<"call-1">>, maps:get(<<"id">>, Call)),
    ?assertEqual(<<"call-1">>, maps:get(<<"tool_call_id">>, ToolResult)).

normalizes_text_response_test() ->
    Provider = #{<<"id">> => <<"chatcmpl-1">>, <<"choices">> => [#{
        <<"finish_reason">> => <<"stop">>,
        <<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => <<"Hola">>}
    }]},
    {ok, Response} = hayata_openai_compatible:normalize_response(Provider),
    ?assertEqual(stop, maps:get(finish_reason, Response)),
    ?assertEqual(<<"chatcmpl-1">>, maps:get(id, Response)),
    ?assertEqual([#{type => text, text => <<"Hola">>}],
                 maps:get(content, maps:get(message, Response))).

normalizes_multiple_tool_calls_test() ->
    Provider = #{<<"choices">> => [#{<<"finish_reason">> => <<"tool_calls">>,
        <<"message">> => #{<<"content">> => <<"Voy">>, <<"tool_calls">> => [
            #{<<"id">> => <<"c1">>, <<"function">> => #{<<"name">> => <<"a">>, <<"arguments">> => <<"{\"x\":1}">>}},
            #{<<"id">> => <<"c2">>, <<"function">> => #{<<"name">> => <<"b">>, <<"arguments">> => <<"{}">>}}
        ]}
    }]},
    {ok, Response} = hayata_openai_compatible:normalize_response(Provider),
    Message = maps:get(message, Response),
    ?assertEqual(2, length(maps:get(tool_calls, Message))),
    ?assertEqual([#{type => text, text => <<"Voy">>}], maps:get(content, Message)).

rejects_malformed_tool_arguments_test() ->
    Provider = #{<<"choices">> => [#{<<"finish_reason">> => <<"tool_calls">>,
        <<"message">> => #{<<"content">> => null, <<"tool_calls">> => [
            #{<<"id">> => <<"c1">>, <<"function">> => #{<<"name">> => <<"a">>, <<"arguments">> => <<"[]">>}}
        ]}
    }]},
    ?assertMatch({error, #{code := invalid_response}}, hayata_openai_compatible:normalize_response(Provider)).

rejects_mixed_valid_and_invalid_tool_calls_test() ->
    Provider = #{<<"choices">> => [#{<<"finish_reason">> => <<"tool_calls">>,
        <<"message">> => #{<<"content">> => null, <<"tool_calls">> => [
            #{<<"id">> => <<"c1">>, <<"function">> => #{<<"name">> => <<"a">>, <<"arguments">> => <<"{}">>}},
            #{<<"id">> => <<>>, <<"function">> => #{<<"name">> => <<"b">>, <<"arguments">> => <<"{}">>}}
        ]}
    }]},
    ?assertMatch({error, #{code := invalid_response}}, hayata_openai_compatible:normalize_response(Provider)).

sse_parser_handles_fragmented_data_and_comments_test() ->
    {ok, [], S1} = hayata_openai_compatible:parse_sse_chunk(<<": ping\ndata: {\"a\":">>, #{buffer => <<>>, data => []}),
    {ok, [{data, <<"{\"a\":1}">>}], _S2} = hayata_openai_compatible:parse_sse_chunk(<<"1}\n\n">>, S1).

sse_parser_recognizes_done_test() ->
    {ok, [done], _} = hayata_openai_compatible:parse_sse_chunk(<<"data: [DONE]\n\n">>, #{buffer => <<>>, data => []}).

streaming_emits_stable_generation_id_and_final_response_test() ->
    Parent = self(),
    Consumer = fun(Event) -> Parent ! {event, Event}, ok end,
    State0 = hayata_openai_compatible:new_stream_state(),
    Chunk1 = #{<<"id">> => <<"chatcmpl-stream">>, <<"choices">> => [#{
        <<"delta">> => #{<<"role">> => <<"assistant">>, <<"content">> => <<"Hel">>},
        <<"finish_reason">> => null
    }]},
    {ok, State1} = hayata_openai_compatible:apply_chat_chunk(Chunk1, Consumer, State0),
    Chunk2 = #{<<"id">> => <<"chatcmpl-stream">>, <<"choices">> => [#{
        <<"delta">> => #{<<"content">> => <<"lo">>},
        <<"finish_reason">> => <<"stop">>
    }]},
    {ok, State2} = hayata_openai_compatible:apply_chat_chunk(Chunk2, Consumer, State1),
    {ok, FinalState} = hayata_openai_compatible:complete_stream(State2, Consumer),
    {ok, Response} = hayata_openai_compatible:finalize_stream(FinalState),
    ?assertEqual(<<"Hello">>, response_text(Response)),
    Events = collect_events([]),
    ?assert(length(Events) >= 4),
    [First | _] = Events,
    GenerationId = maps:get(generation_id, First),
    ?assert(lists:all(fun(E) -> maps:get(generation_id, E) =:= GenerationId end, Events)).

streaming_rejects_inconsistent_ids_test() ->
    Consumer = fun(_Event) -> ok end,
    S0 = hayata_openai_compatible:new_stream_state(),
    C1 = #{<<"id">> => <<"one">>, <<"choices">> => [#{
        <<"delta">> => #{<<"content">> => <<"a">>}, <<"finish_reason">> => null
    }]},
    {ok, S1} = hayata_openai_compatible:apply_chat_chunk(C1, Consumer, S0),
    C2 = #{<<"id">> => <<"two">>, <<"choices">> => [#{
        <<"delta">> => #{<<"content">> => <<"b">>}, <<"finish_reason">> => null
    }]},
    ?assertMatch({error, #{code := invalid_response}}, hayata_openai_compatible:apply_chat_chunk(C2, Consumer, S1)).

streaming_consumer_cancellation_is_normalized_test() ->
    Consumer = fun(_Event) -> {error, stopped} end,
    Chunk = #{<<"id">> => <<"one">>, <<"choices">> => [#{
        <<"delta">> => #{<<"content">> => <<"a">>}, <<"finish_reason">> => null
    }]},
    ?assertMatch({error, #{code := cancelled, retryable := false}},
        hayata_openai_compatible:apply_chat_chunk(Chunk, Consumer,
            hayata_openai_compatible:new_stream_state())).

streaming_error_payload_classifies_rate_limit_test() ->
    Event = #{<<"error">> => #{<<"code">> => <<"rate_limit_exceeded">>}},
    ?assertMatch({error, #{code := rate_limited, retryable := true}},
        hayata_openai_compatible:apply_chat_chunk(Event, fun(_) -> ok end,
            hayata_openai_compatible:new_stream_state())).

-spec collect_events(list()) -> list().
collect_events(Acc) ->
    receive
        {event, Event} -> collect_events([Event | Acc])
    after 0 -> lists:reverse(Acc)
    end.

-spec response_text(map()) -> binary().
response_text(Response) ->
    Message = maps:get(message, Response),
    [Block] = maps:get(content, Message),
    maps:get(text, Block).

http_request_posts_to_configured_path_without_api_key_test() ->
    {ok, _} = application:ensure_all_started(inets),
    ResponseBody = <<"{\"id\":\"local-1\",\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"OK\"}}]}">>,
    {Port, ServerPid, TestRef} = start_http_server(ResponseBody),
    Config = #{base_url => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port) ++ "/v1"),
               api_key => undefined, timeout => 5000},
    Request = #{model => <<"local-model">>, messages => [#{role => user, content => [#{type => text, text => <<"Hi">>}]}]},
    try
        ?assertMatch({ok, #{finish_reason := stop}}, hayata_openai_compatible:generate(Request, Config)),
        receive
            {http_request, TestRef, RequestLine, Headers, Body} ->
                ?assertMatch(<<"POST /v1/chat/completions HTTP/1.1">>, RequestLine),
                ?assertEqual(nomatch, string:find(string:lowercase(binary_to_list(Headers)), "authorization:")),
                Payload = json:decode(Body),
                ?assertEqual(<<"local-model">>, maps:get(<<"model">>, Payload))
        after 5000 -> error(http_request_not_received)
        end
    after exit(ServerPid, kill) end.

http_custom_headers_and_custom_path_test() ->
    {ok, _} = application:ensure_all_started(inets),
    ResponseBody = <<"{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"OK\"}}]}">>,
    {Port, ServerPid, TestRef} = start_http_server(ResponseBody),
    Config = #{base_url => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port) ++ "/api"),
               chat_completions_path => <<"/v9/chat/completions">>,
               headers => #{<<"x-custom-token">> => <<"local-secret">>}, timeout => 5000},
    Request = #{model => <<"local-model">>, messages => []},
    try
        ?assertMatch({ok, _}, hayata_openai_compatible:generate(Request, Config)),
        receive
            {http_request, TestRef, RequestLine, Headers, _Body} ->
                ?assertMatch(<<"POST /api/v9/chat/completions HTTP/1.1">>, RequestLine),
                ?assertNotEqual(nomatch, binary:match(string:lowercase(Headers), <<"x-custom-token: local-secret">>))
        after 5000 -> error(http_request_not_received)
        end
    after exit(ServerPid, kill) end.


malformed_stream_delta_is_rejected_test() ->
    Event = #{<<"id">> => <<"bad-delta">>, <<"choices">> => [#{
        <<"delta">> => <<"not-a-map">>, <<"finish_reason">> => null
    }]},
    ?assertMatch({error, #{code := invalid_response}},
        hayata_openai_compatible:apply_chat_chunk(Event, fun(_) -> ok end,
            hayata_openai_compatible:new_stream_state())).

malformed_stream_tool_function_is_rejected_test() ->
    Event = #{<<"id">> => <<"bad-tool">>, <<"choices">> => [#{
        <<"delta">> => #{<<"tool_calls">> => [#{
            <<"index">> => 0, <<"function">> => <<"not-a-map">>
        }]}, <<"finish_reason">> => null
    }]},
    ?assertMatch({error, #{code := invalid_response}},
        hayata_openai_compatible:apply_chat_chunk(Event, fun(_) -> ok end,
            hayata_openai_compatible:new_stream_state())).

malformed_stream_content_is_rejected_test() ->
    Event = #{<<"id">> => <<"bad-content">>, <<"choices">> => [#{
        <<"delta">> => #{<<"content">> => 42}, <<"finish_reason">> => null
    }]},
    ?assertMatch({error, #{code := invalid_response}},
        hayata_openai_compatible:apply_chat_chunk(Event, fun(_) -> ok end,
            hayata_openai_compatible:new_stream_state())).

malformed_stream_tool_calls_collection_is_rejected_test() ->
    Event = #{<<"id">> => <<"bad-tools">>, <<"choices">> => [#{
        <<"delta">> => #{<<"tool_calls">> => #{<<"unexpected">> => true}},
        <<"finish_reason">> => null
    }]},
    ?assertMatch({error, #{code := invalid_response}},
        hayata_openai_compatible:apply_chat_chunk(Event, fun(_) -> ok end,
            hayata_openai_compatible:new_stream_state())).

http_stream_request_emits_events_and_returns_final_response_test() ->
    {ok, _} = application:ensure_all_started(inets),
    {Port, ServerPid, TestRef} = start_stream_http_server(),
    Config = #{base_url => list_to_binary("http://127.0.0.1:" ++ integer_to_list(Port) ++ "/v1"),
               timeout => 5000, connect_timeout => 5000},
    Request = #{model => <<"local-model">>, messages => [#{role => user,
        content => [#{type => text, text => <<"Hi">>}]}]},
    Parent = self(),
    Consumer = fun(Event) -> Parent ! {stream_event, Event}, ok end,
    try
        Result = hayata_openai_compatible:generate_stream(Request, Config, Consumer),
        ?assertMatch({ok, #{finish_reason := stop}}, Result),
        ?assertEqual(<<"Hello">>, response_text(element(2, Result))),
        receive
            {http_request, TestRef, RequestLine, _Headers, Body} ->
                ?assertMatch(<<"POST /v1/chat/completions HTTP/1.1">>, RequestLine),
                Payload = json:decode(Body),
                ?assertEqual(true, maps:get(<<"stream">>, Payload))
        after 5000 -> error(http_stream_request_not_received)
        end,
        Events = collect_stream_events([]),
        ?assert(lists:any(fun(E) -> maps:get(type, E) =:= content_delta end, Events)),
        ?assert(lists:any(fun(E) -> maps:get(type, E) =:= generation_completed end, Events)),
        [First | _] = Events,
        GenerationId = maps:get(generation_id, First),
        ?assert(lists:all(fun(E) -> maps:get(generation_id, E) =:= GenerationId end, Events))
    after
        exit(ServerPid, kill)
    end.

rejects_missing_tool_function_test() ->
    Provider = #{
        <<"choices">> => [
            #{
                <<"finish_reason">> => <<"tool_calls">>,
                <<"message">> => #{
                    <<"content">> => null,
                    <<"tool_calls">> => [
                        #{<<"id">> => <<"call-1">>}
                    ]
                }
            }
        ]
    },
    ?assertMatch(
        {error, #{code := invalid_response}},
        hayata_openai_compatible:normalize_response(Provider)
    ).

rejects_malformed_tool_function_test() ->
    Provider = #{
        <<"choices">> => [
            #{
                <<"finish_reason">> => <<"tool_calls">>,
                <<"message">> => #{
                    <<"content">> => null,
                    <<"tool_calls">> => [
                        #{
                            <<"id">> => <<"call-1">>,
                            <<"function">> => <<"not-a-map">>
                        }
                    ]
                }
            }
        ]
    },
    ?assertMatch(
        {error, #{code := invalid_response}},
        hayata_openai_compatible:normalize_response(Provider)
    ).

-spec collect_stream_events(list()) -> list().
collect_stream_events(Acc) ->
    receive
        {stream_event, Event} -> collect_stream_events([Event | Acc])
    after 0 -> lists:reverse(Acc)
    end.

-spec start_stream_http_server() -> {inet:port_number(), pid(), reference()}.
start_stream_http_server() ->
    {ok, ListenSocket} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, {_Address, Port}} = inet:sockname(ListenSocket),
    Parent = self(),
    TestRef = make_ref(),
    ServerPid = spawn(fun() ->
        {ok, Socket} = gen_tcp:accept(ListenSocket, 5000),
        {HeaderBlock, InitialBody} = receive_headers(Socket, <<>>),
        [RequestLine | HeaderLines] = binary:split(HeaderBlock, <<"\r\n">>, [global]),
        Headers = iolist_to_binary(lists:join(<<"\r\n">>, HeaderLines)),
        Length = request_length(HeaderLines),
        Body = receive_body(Socket, InitialBody, Length),
        Parent ! {http_request, TestRef, RequestLine, Headers, Body},
        Sse = <<
            "data: {\"id\":\"chatcmpl-local\",\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"Hel\"},\"finish_reason\":null}]}\n\n",
            "data: {\"id\":\"chatcmpl-local\",\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":\"stop\"}]}\n\n",
            "data: [DONE]\n\n"
        >>,
        Header = <<"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ",
            (integer_to_binary(byte_size(Sse)))/binary,
            "\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n">>,
        ok = gen_tcp:send(Socket, Header),
        Split = byte_size(Sse) div 2,
        <<First:Split/binary, Second/binary>> = Sse,
        ok = gen_tcp:send(Socket, First),
        timer:sleep(20),
        ok = gen_tcp:send(Socket, Second),
        gen_tcp:close(Socket),
        gen_tcp:close(ListenSocket)
    end),
    {Port, ServerPid, TestRef}.

-spec start_http_server(binary()) -> {inet:port_number(), pid(), reference()}.
start_http_server(ResponseBody) ->
    {ok, ListenSocket} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, {_Address, Port}} = inet:sockname(ListenSocket),
    Parent = self(),
    TestRef = make_ref(),
    ServerPid = spawn(fun() ->
        {ok, Socket} = gen_tcp:accept(ListenSocket, 5000),
        {HeaderBlock, InitialBody} = receive_headers(Socket, <<>>),
        [RequestLine | HeaderLines] = binary:split(HeaderBlock, <<"\r\n">>, [global]),
        Headers = iolist_to_binary(lists:join(<<"\r\n">>, HeaderLines)),
        Length = request_length(HeaderLines),
        Body = receive_body(Socket, InitialBody, Length),
        Parent ! {http_request, TestRef, RequestLine, Headers, Body},
        Response = <<"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ",
            (integer_to_binary(byte_size(ResponseBody)))/binary,
            "\r\nConnection: close\r\n\r\n", ResponseBody/binary>>,
        ok = gen_tcp:send(Socket, Response),
        gen_tcp:close(Socket), gen_tcp:close(ListenSocket)
    end),
    {Port, ServerPid, TestRef}.

-spec receive_headers(port(), binary()) -> {binary(), binary()}.
receive_headers(Socket, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        {Pos, 4} ->
            {binary:part(Acc, 0, Pos), binary:part(Acc, Pos + 4, byte_size(Acc) - Pos - 4)};
        nomatch ->
            {ok, Data} = gen_tcp:recv(Socket, 0, 5000),
            receive_headers(Socket, <<Acc/binary, Data/binary>>)
    end.

-spec request_length([binary()]) -> non_neg_integer().
request_length(Lines) ->
    case [string:trim(binary_to_list(V)) || Line <- Lines,
          {K, V} <- [split_header(Line)],
          string:lowercase(binary_to_list(K)) =:= "content-length"] of
        [Value | _] -> list_to_integer(Value);
        [] -> 0
    end.
-spec split_header(binary()) -> {binary(), binary()}.
split_header(Line) ->
    [K, V] = binary:split(Line, <<":">>), {K, V}.
-spec receive_body(port(), binary(), non_neg_integer()) -> binary().
receive_body(_Socket, Body, Length) when byte_size(Body) >= Length -> binary:part(Body, 0, Length);
receive_body(Socket, Body, Length) ->
    {ok, Data} = gen_tcp:recv(Socket, 0, 5000),
    receive_body(Socket, <<Body/binary, Data/binary>>, Length).
