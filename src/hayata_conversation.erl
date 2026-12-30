-module(hayata_conversation).

-export([
    run/5,
    validate_options/1
]).

-type options() :: #{
    strategy => none | sliding_window | summarize,
    max_turns => non_neg_integer(),
    budget := map(),
    tools => list(),
    max_tool_iterations => pos_integer(),
    summarization => map()
}.

%% @doc Executes a conversation turn and returns a state update.
-spec run(function(), map(), [map()], map(), options()) -> map().
run(LLM, LLMConfig, Messages, Question, Options)
        when is_function(LLM, 1),
             is_map(LLMConfig),
             is_list(Messages),
             is_map(Question),
             is_map(Options) ->
    case validate_input(Question, Options) of
        ok ->
            execute_turn(
                LLM,
                LLMConfig,
                Messages,
                Question,
                Options
            );
        {error, Reason} ->
            error_state(Messages, Question, valid_summary(Options), Reason)
    end;
run(_LLM, _LLMConfig, Messages, Question, _Options)
        when is_list(Messages), is_map(Question) ->
    error_state(
        Messages,
        Question,
        undefined,
        invalid_request
    );
run(_LLM, _LLMConfig, _Messages, _Question, _Options) ->
    error_state([], undefined, undefined, invalid_request).

-spec validate_options(map()) -> ok | {error, term()}.
validate_options(Options) when is_map(Options) ->
    Strategy = maps:get(strategy, Options, summarize),
    MaxTurns = maps:get(max_turns, Options, 10),
    MaxIterations = maps:get(max_tool_iterations, Options, 5),
    Budget = maps:get(budget, Options, undefined),
    Tools = maps:get(tools, Options, []),
    Summarization = maps:get(summarization, Options, #{}),
    Summary = maps:get(conversation_summary, Options, undefined),

    case {
        valid_strategy(Strategy),
        is_integer(MaxTurns) andalso MaxTurns >= 0,
        is_integer(MaxIterations) andalso MaxIterations > 0,
        is_map(Budget),
        is_list(Tools),
        is_map(Summarization),
        is_binary(Summary) orelse Summary =:= undefined
    } of
        {true, true, true, true, true, true, true} ->
            ok;
        _ ->
            {error, invalid_options}
    end;
validate_options(_Options) ->
    {error, invalid_options}.

-spec validate_input(map(), map()) -> ok | {error, term()}.
validate_input(
    #{role := user, content := Content},
    Options
) when is_list(Content) ->
    validate_options(Options);
validate_input(_Question, _Options) ->
    {error, invalid_question}.

-spec valid_strategy(term()) -> boolean().
valid_strategy(Strategy) ->
    lists:member(Strategy, [none, sliding_window, summarize]).

-spec execute_turn(
    function(),
    map(),
    [map()],
    map(),
    map()
) -> map().
execute_turn(LLM, LLMConfig, Messages, Question, Options) ->
    PreviousSummary = maps:get(
        conversation_summary,
        Options,
        undefined
    ),
    Strategy = maps:get(strategy, Options, summarize),
    HistoryOptions = #{max_turns => maps:get(max_turns, Options, 10)},

    case hayata_history:select(Messages, Strategy, HistoryOptions) of
        {ok, Selection} ->
            summarize_history(
                LLM,
                LLMConfig,
                Messages,
                Question,
                PreviousSummary,
                Selection,
                Options
            );
        {error, Reason} ->
            error_state(Messages, Question, PreviousSummary, Reason)
    end.

-spec summarize_history(
    function(),
    map(),
    [map()],
    map(),
    binary() | undefined,
    map(),
    map()
) -> map().
summarize_history(
    LLM,
    LLMConfig,
    Messages,
    Question,
    PreviousSummary,
    Selection,
    Options
) ->
    ToSummarize = maps:get(to_summarize, Selection, []),
    Budget = maps:get(budget, Options),

    case summarize_if_needed(
        LLM,
        LLMConfig,
        PreviousSummary,
        ToSummarize,
        maps:get(summarization, Options, #{}),
        Budget
    ) of
        {ok, Summary} ->
            prepare_request(
                LLM,
                LLMConfig,
                Messages,
                Question,
                Summary,
                Selection,
                Options
            );
        {error, Reason} ->
            error_state(
                Messages,
                Question,
                PreviousSummary,
                {summarization_failed, Reason}
            )
    end.

-spec summarize_if_needed(
    function(),
    map(),
    binary() | undefined,
    [map()],
    map(),
    map()
) -> {ok, binary() | undefined} | {error, term()}.
summarize_if_needed(
    _LLM,
    _LLMConfig,
    Summary,
    [],
    _Options,
    _Budget
) ->
    {ok, Summary};
summarize_if_needed(
    LLM,
    LLMConfig,
    PreviousSummary,
    Messages,
    Options,
    Budget
) ->
    hayata_summarizer:summarize(
        LLM,
        LLMConfig,
        PreviousSummary,
        Messages,
        Options,
        Budget
    ).

-spec prepare_request(
    function(),
    map(),
    [map()],
    map(),
    binary() | undefined,
    map(),
    map()
) -> map().
prepare_request(
    LLM,
    LLMConfig,
    Messages,
    Question,
    Summary,
    Selection,
    Options
) ->
    SelectedMessages = maps:get(messages, Selection),
    ContextMessages = add_summary(Summary, SelectedMessages),
    RequestMessages = ContextMessages ++ [Question],
    Tools = maps:get(tools, Options, []),

    case tool_definitions(Tools) of
        {ok, Definitions} ->
            Request = add_tool_definitions(
                #{messages => RequestMessages},
                Definitions
            ),

            case hayata_token_budget:validate(
                LLMConfig,
                Request,
                maps:get(budget, Options)
            ) of
                {ok, BudgetResult} ->
                    execute_request(
                        LLM,
                        LLMConfig,
                        Messages,
                        Question,
                        Summary,
                        Request,
                        BudgetResult,
                        Options
                    );
                {error, Reason} ->
                    error_state(
                        Messages,
                        Question,
                        Summary,
                        Reason
                    )
            end;
        {error, Reason} ->
            error_state(
                Messages,
                Question,
                Summary,
                {invalid_tools, Reason}
            )
    end.

-spec add_summary(binary() | undefined, [map()]) -> [map()].
add_summary(Summary, Messages)
        when is_binary(Summary), byte_size(Summary) > 0 ->
    SummaryMessage = #{
        role => developer,
        content => [
            #{
                type => text,
                text => <<"Conversation summary:\n", Summary/binary>>
            }
        ]
    },
    [SummaryMessage | Messages];
add_summary(_Summary, Messages) ->
    Messages.

-spec execute_request(
    function(),
    map(),
    [map()],
    map(),
    binary() | undefined,
    map(),
    map(),
    map()
) -> map().
execute_request(
    LLM,
    LLMConfig,
    Messages,
    Question,
    Summary,
    Request,
    BudgetResult,
    Options
) ->
    Tools = maps:get(tools, Options, []),
    MaxIterations = maps:get(max_tool_iterations, Options, 5),
    Budget = maps:get(budget, Options),

    Validator = fun(UpdatedRequest) ->
        case hayata_token_budget:validate(
            LLMConfig,
            UpdatedRequest,
            Budget
        ) of
            {ok, UpdatedBudgetResult} ->
                {ok, UpdatedBudgetResult};
            {error, Reason} ->
                {error, Reason}
        end
    end,

    case hayata_tool_loop:run_with_trace(
        LLM,
        Request,
        Tools,
        MaxIterations,
        Validator
    ) of
        {ok, Result} ->
            FinalBudgetResult = maps:get(
                validation_result,
                Result,
                BudgetResult
            ),
            success_state(
                Messages,
                Result,
                Summary,
                FinalBudgetResult
            );
        {error, Reason, Trace} ->
            FinalBudgetResult = maps:get(
                validation_result,
                Trace,
                BudgetResult
            ),
            partial_error_state(
                Messages,
                Question,
                Summary,
                Trace,
                FinalBudgetResult,
                Reason
            )
    end.

-spec success_state(
    [map()],
    map(),
    binary() | undefined,
    map()
) -> map().
success_state(Messages, Result, Summary, BudgetResult) ->
    TurnMessages = maps:get(turn_messages, Result),

    #{
        messages => Messages ++ TurnMessages,
        response => maps:get(response, Result),
        conversation_summary => Summary,
        conversation_error => undefined,
        conversation_budget => BudgetResult,
        conversation_iterations => maps:get(iterations, Result)
    }.

-spec partial_error_state(
    [map()],
    map(),
    binary() | undefined,
    map(),
    map(),
    term()
) -> map().
partial_error_state(
    Messages,
    _Question,
    Summary,
    Trace,
    BudgetResult,
    Reason
) ->
    TurnMessages = maps:get(turn_messages, Trace, []),
    UpdatedMessages = Messages ++ TurnMessages,

    #{
        messages => UpdatedMessages,
        response => undefined,
        conversation_summary => Summary,
        conversation_error => Reason,
        conversation_budget => BudgetResult,
        conversation_iterations => maps:get(iterations, Trace, 0),
        conversation_pending_tool_calls => maps:get(
            pending_tool_calls,
            Trace,
            []
        )
    }.

-spec error_state(
    [map()],
    map() | undefined,
    binary() | undefined,
    term()
) -> map().
error_state(Messages, Question, Summary, Reason) ->
    UpdatedMessages = append_question(Messages, Question),

    #{
        messages => UpdatedMessages,
        response => undefined,
        conversation_summary => Summary,
        conversation_error => Reason
    }.

-spec append_question([map()], map() | undefined) -> [map()].
append_question(
    Messages,
    #{role := user, content := Content} = Question
) when is_list(Content) ->
    Messages ++ [Question];
append_question(Messages, _Question) ->
    Messages.

-spec valid_summary(map()) -> binary() | undefined.
valid_summary(Options) ->
    case maps:get(conversation_summary, Options, undefined) of
        Summary when is_binary(Summary) ->
            Summary;
        _ ->
            undefined
    end.

-spec tool_definitions(list()) -> {ok, [map()]} | {error, term()}.
tool_definitions([]) ->
    {ok, []};
tool_definitions(Tools) ->
    hayata_tool:definitions(Tools).

-spec add_tool_definitions(map(), [map()]) -> map().
add_tool_definitions(Request, []) ->
    Request;
add_tool_definitions(Request, Definitions) ->
    maps:put(tools, Definitions, Request).
