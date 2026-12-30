-module(hayata_tool_loop).

-export([
    run/4,
    run_with_trace/4,
    run_with_trace/5
]).

%% @doc Runs an LLM interaction loop with controlled tool execution.
-spec run(function(), map(), list(), pos_integer()) ->
    {ok, map()} | {error, term()}.
run(_LLM, _Request, _Tools, MaxIterations)
        when not is_integer(MaxIterations);
             MaxIterations =< 0 ->
    {error, invalid_max_iterations};
run(LLM, Request, Tools, MaxIterations)
        when is_function(LLM, 1),
             is_map(Request),
             is_list(Tools) ->
    case maps:get(messages, Request, undefined) of
        Messages when is_list(Messages) ->
            case prepare_tools(Tools) of
                {ok, Definitions} ->
                    loop(
                        LLM,
                        Request,
                        Tools,
                        Definitions,
                        MaxIterations,
                        0
                    );
                {error, Reason} ->
                    {error, {invalid_tools, Reason}}
            end;
        _Other ->
            {error, invalid_request}
    end;
run(_LLM, _Request, _Tools, _MaxIterations) ->
    {error, invalid_request}.

%% @doc Runs an LLM interaction loop and preserves the completed turn trace.
-spec run_with_trace(function(), map(), list(), pos_integer()) ->
    {ok, map()} | {error, term(), map()}.
run_with_trace(LLM, Request, Tools, MaxIterations) ->
    run_with_trace(
        LLM,
        Request,
        Tools,
        MaxIterations,
        fun(_UpdatedRequest) -> ok end
    ).

-spec run_with_trace(function(), map(), list(), pos_integer(), function()) ->
    {ok, map()} | {error, term(), map()}.
run_with_trace(_LLM, _Request, _Tools, MaxIterations, _Validator)
        when not is_integer(MaxIterations);
             MaxIterations =< 0 ->
    {error, invalid_max_iterations, empty_trace()};
run_with_trace(LLM, Request, Tools, MaxIterations, Validator)
        when is_function(LLM, 1),
             is_map(Request),
             is_list(Tools),
             is_function(Validator, 1) ->
    case maps:get(messages, Request, undefined) of
        Messages when is_list(Messages) ->
            case initial_turn_messages(Messages) of
                {ok, TurnMessages} ->
                    case prepare_tools(Tools) of
                        {ok, Definitions} ->
                            loop_with_trace(
                                LLM,
                                Request,
                                Tools,
                                Definitions,
                                MaxIterations,
                                0,
                                TurnMessages,
                                Validator
                            );
                        {error, Reason} ->
                            trace_error(
                                {invalid_tools, Reason},
                                TurnMessages,
                                0,
                                []
                            )
                    end;
                {error, Reason} ->
                    trace_error(Reason, [], 0, [])
            end;
        _Other ->
            trace_error(invalid_request, [], 0, [])
    end;
run_with_trace(_LLM, _Request, _Tools, _MaxIterations, _Validator) ->
    trace_error(invalid_request, [], 0, []).

-spec initial_turn_messages([map()]) ->
    {ok, [map()]} | {error, invalid_request}.
initial_turn_messages(Messages) ->
    case lists:reverse(Messages) of
        [#{role := user, content := Content} = Question | _Rest]
                when is_list(Content) ->
            {ok, [Question]};
        _ ->
            {error, invalid_request}
    end.

-spec loop_with_trace(
    function(),
    map(),
    list(),
    [map()],
    pos_integer(),
    non_neg_integer(),
    [map()],
    function()
) -> {ok, map()} | {error, term(), map()}.
loop_with_trace(
    LLM,
    Request,
    Tools,
    Definitions,
    MaxIterations,
    Iterations,
    TurnMessages,
    Validator
) ->
    LLMRequest = add_tool_definitions(Request, Definitions),
    CurrentIteration = Iterations + 1,

    case call_llm(LLM, LLMRequest) of
        {ok, Response} ->
            case response_tool_calls(Response) of
                {ok, []} ->
                    finish_with_trace(
                        Response,
                        Request,
                        CurrentIteration,
                        TurnMessages
                    );
                {ok, ToolCalls} when CurrentIteration >= MaxIterations ->
                    trace_error(
                        max_iterations_reached,
                        TurnMessages,
                        CurrentIteration,
                        ToolCalls
                    );
                {ok, ToolCalls} ->
                    continue_with_tools_trace(
                        LLM,
                        Request,
                        Tools,
                        Definitions,
                        MaxIterations,
                        CurrentIteration,
                        Response,
                        ToolCalls,
                        TurnMessages,
                        Validator
                    );
                {error, Reason} ->
                    trace_error(
                        Reason,
                        TurnMessages,
                        CurrentIteration,
                        []
                    )
            end;
        {error, Reason} ->
            trace_error(
                {llm_failed, Reason},
                TurnMessages,
                CurrentIteration,
                []
            )
    end.

-spec finish_with_trace(map(), map(), pos_integer(), [map()]) ->
    {ok, map()}.
finish_with_trace(Response, Request, Iterations, TurnMessages) ->
    Messages = maps:get(messages, Request),
    Message = maps:get(message, Response),

    {ok, #{
        response => Response,
        messages => Messages ++ [Message],
        turn_messages => TurnMessages ++ [Message],
        iterations => Iterations
    }}.

-spec continue_with_tools_trace(
    function(),
    map(),
    list(),
    [map()],
    pos_integer(),
    pos_integer(),
    map(),
    [map()],
    [map()],
    function()
) -> {ok, map()} | {error, term(), map()}.

continue_with_tools_trace(
    LLM,
    Request,
    Tools,
    Definitions,
    MaxIterations,
    Iterations,
    Response,
    ToolCalls,
    TurnMessages,
    Validator
) ->
    Messages = maps:get(messages, Request),
    AssistantMessage = maps:get(message, Response),

    case execute_calls(ToolCalls, Tools, []) of
        {ok, ToolMessages} ->
            CompletedMessages = [AssistantMessage | ToolMessages],
            UpdatedRequest = Request#{
                messages => Messages ++ CompletedMessages
            },

            case validate_request(Validator, UpdatedRequest) of
                {ok, ValidationResult} ->
                    Result = loop_with_trace(
                        LLM,
                        UpdatedRequest,
                        Tools,
                        Definitions,
                        MaxIterations,
                        Iterations,
                        TurnMessages ++ CompletedMessages,
                        Validator
                    ),
                    attach_validation_result(Result, ValidationResult);
                {error, Reason} ->
                    trace_error(
                        Reason,
                        TurnMessages ++ CompletedMessages,
                        Iterations,
                        []
                    )
            end;
        {error, Reason} ->
            trace_error(
                Reason,
                TurnMessages,
                Iterations,
                ToolCalls
            )
    end.

-spec trace_error(term(), [map()], non_neg_integer(), [map()]) ->
    {error, term(), map()}.
trace_error(Reason, TurnMessages, Iterations, PendingToolCalls) ->
    {error, Reason, #{
        turn_messages => TurnMessages,
        iterations => Iterations,
        pending_tool_calls => PendingToolCalls
    }}.

-spec empty_trace() -> map().
empty_trace() ->
    #{
        turn_messages => [],
        iterations => 0,
        pending_tool_calls => []
    }.

-spec prepare_tools(list()) -> {ok, [map()]} | {error, term()}.
prepare_tools([]) ->
    {ok, []};
prepare_tools(Tools) ->
    hayata_tool:definitions(Tools).

-spec loop(
    function(),
    map(),
    list(),
    [map()],
    pos_integer(),
    non_neg_integer()
) -> {ok, map()} | {error, term()}.
loop(LLM, Request, Tools, Definitions, MaxIterations, Iterations) ->
    LLMRequest = add_tool_definitions(Request, Definitions),
    CurrentIteration = Iterations + 1,

    case call_llm(LLM, LLMRequest) of
        {ok, Response} ->
            case response_tool_calls(Response) of
                {ok, []} ->
                    finish(Response, Request, CurrentIteration);
                {ok, ToolCalls} when CurrentIteration >= MaxIterations ->
                    _ = ToolCalls,
                    {error, max_iterations_reached};
                {ok, ToolCalls} ->
                    continue_with_tools(
                        LLM,
                        Request,
                        Tools,
                        Definitions,
                        MaxIterations,
                        CurrentIteration,
                        Response,
                        ToolCalls
                    );
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, {llm_failed, Reason}}
    end.

-spec add_tool_definitions(map(), [map()]) -> map().
add_tool_definitions(Request, []) ->
    maps:remove(tools, Request);
add_tool_definitions(Request, Definitions) ->
    maps:put(tools, Definitions, Request).

-spec call_llm(function(), map()) ->
    {ok, map()} | {error, term()}.
call_llm(LLM, Request) ->
    try LLM(Request) of
        {ok, Response} when is_map(Response) ->
            validate_response_shape(Response);
        {error, Reason} ->
            {error, Reason};
        _Other ->
            {error, invalid_llm_response}
    catch
        _Class:_Reason ->
            {error, llm_call_failed}
    end.

-spec validate_response_shape(map()) ->
    {ok, map()} | {error, invalid_llm_response}.
validate_response_shape(
    #{
        message := #{role := assistant, content := Content},
        finish_reason := FinishReason
    } = Response
) when is_list(Content), is_atom(FinishReason) ->
    case valid_finish_reason(FinishReason) of
        true ->
            case response_tool_calls(Response) of
                {ok, ToolCalls} ->
                    case validate_finish_reason_consistency(
                        FinishReason,
                        ToolCalls
                    ) of
                        ok ->
                            {ok, Response};
                        {error, _Reason} ->
                            {error, invalid_llm_response}
                    end;
                {error, _Reason} ->
                    {error, invalid_llm_response}
            end;
        false ->
            {error, invalid_llm_response}
    end;
validate_response_shape(_Response) ->
    {error, invalid_llm_response}.

-spec valid_finish_reason(atom()) -> boolean().
valid_finish_reason(FinishReason) ->
    lists:member(
        FinishReason,
        [
            stop,
            length,
            tool_calls,
            content_filter
        ]
    ).

-spec validate_finish_reason_consistency(atom(), [map()]) ->
    ok | {error, invalid_finish_reason}.
validate_finish_reason_consistency(tool_calls, [_First | _Rest]) ->
    ok;
validate_finish_reason_consistency(tool_calls, []) ->
    {error, invalid_finish_reason};
validate_finish_reason_consistency(_FinishReason, []) ->
    ok;
validate_finish_reason_consistency(_FinishReason, _ToolCalls) ->
    {error, invalid_finish_reason}.

-spec response_tool_calls(map()) ->
    {ok, [map()]} | {error, invalid_tool_calls}.
response_tool_calls(#{message := Message}) ->
    case maps:find(tool_calls, Message) of
        error ->
            {ok, []};
        {ok, ToolCalls} when is_list(ToolCalls) ->
            validate_tool_calls(ToolCalls);
        {ok, _Other} ->
            {error, invalid_tool_calls}
    end.

-spec validate_tool_calls(list()) ->
    {ok, [map()]} | {error, invalid_tool_calls}.
validate_tool_calls([]) ->
    {ok, []};
validate_tool_calls([
    #{
        id := Id,
        name := Name,
        arguments := Arguments
    } = ToolCall | Rest
]) when is_binary(Id), byte_size(Id) > 0,
       is_binary(Name), byte_size(Name) > 0,
       is_map(Arguments) ->
    case validate_tool_calls(Rest) of
        {ok, ValidRest} ->
            {ok, [ToolCall | ValidRest]};
        {error, Reason} ->
            {error, Reason}
    end;
validate_tool_calls(_ToolCalls) ->
    {error, invalid_tool_calls}.

-spec finish(map(), map(), pos_integer()) -> {ok, map()}.
finish(Response, Request, Iterations) ->
    Messages = maps:get(messages, Request),
    Message = maps:get(message, Response),
    UpdatedMessages = Messages ++ [Message],

    {ok, #{
        response => Response,
        messages => UpdatedMessages,
        iterations => Iterations
    }}.

-spec continue_with_tools(
    function(),
    map(),
    list(),
    [map()],
    pos_integer(),
    pos_integer(),
    map(),
    [map()]
) -> {ok, map()} | {error, term()}.
continue_with_tools(
    LLM,
    Request,
    Tools,
    Definitions,
    MaxIterations,
    Iterations,
    Response,
    ToolCalls
) ->
    Messages = maps:get(messages, Request),
    AssistantMessage = maps:get(message, Response),

    case execute_calls(ToolCalls, Tools, []) of
        {ok, ToolMessages} ->
            UpdatedMessages =
                Messages ++ [AssistantMessage] ++ ToolMessages,
            UpdatedRequest = maps:put(
                messages,
                UpdatedMessages,
                Request
            ),
            loop(
                LLM,
                UpdatedRequest,
                Tools,
                Definitions,
                MaxIterations,
                Iterations
            );
        {error, Reason} ->
            {error, Reason}
    end.

-spec execute_calls([map()], list(), [map()]) ->
    {ok, [map()]} | {error, term()}.
execute_calls([ToolCall | Rest], Tools, Acc) ->
    Id = maps:get(id, ToolCall),
    Name = maps:get(name, ToolCall),
    Arguments = maps:get(arguments, ToolCall),

    Result = hayata_tool:execute(Name, Arguments, Tools),
    Message = tool_result_message(Id, Name, Result),

    execute_calls(Rest, Tools, [Message | Acc]);
execute_calls([], _Tools, Acc) ->
    {ok, lists:reverse(Acc)}.

-spec tool_result_message(binary(), binary(), term()) -> map().
tool_result_message(Id, Name, Result) ->
    #{
        role => tool,
        tool_call_id => Id,
        name => Name,
        content => [
            #{
                type => text,
                text => encode_tool_result(Result)
            }
        ]
    }.

-spec encode_tool_result(term()) -> binary().
encode_tool_result({ok, Result}) ->
    encode_json(Result);
encode_tool_result({error, _Reason}) ->
    encode_json(#{error => <<"tool_execution_failed">>});
encode_tool_result(Result) ->
    encode_json(Result).

-spec encode_json(term()) -> binary().
encode_json(Term) ->
    try iolist_to_binary(json:encode(Term)) of
        JSON ->
            JSON
    catch
        _:_ ->
            <<"{\"error\":\"tool_result_not_serializable\"}">>
    end.

-spec validate_request(fun((map()) -> term()), map()) ->
    {ok, term()} | {error, term()}.
validate_request(Validator, Request) ->
    try Validator(Request) of
        ok ->
            {ok, undefined};
        {ok, ValidationResult} ->
            {ok, ValidationResult};
        {error, Reason} ->
            {error, Reason};
        _Other ->
            {error, invalid_request_validator}
    catch
        _:_ ->
            {error, request_validation_failed}
    end.

-spec attach_validation_result(
    {ok, map()} | {error, term(), map()},
    term()
) ->
    {ok, map()} | {error, term(), map()}.
attach_validation_result({ok, Result}, undefined) ->
    {ok, Result};
attach_validation_result({ok, Result}, ValidationResult) ->
    case maps:is_key(validation_result, Result) of
        true ->
            {ok, Result};
        false ->
            {ok, Result#{validation_result => ValidationResult}}
    end;
attach_validation_result({error, Reason, Trace}, undefined) ->
    {error, Reason, Trace};
attach_validation_result({error, Reason, Trace}, ValidationResult) ->
    case maps:is_key(validation_result, Trace) of
        true ->
            {error, Reason, Trace};
        false ->
            {error, Reason, Trace#{validation_result => ValidationResult}}
    end.
