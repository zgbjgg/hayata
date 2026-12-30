-module(hayata_conversation_tests).

-include_lib("eunit/include/eunit.hrl").

run_returns_final_response_test() ->
    LLM = text_llm(<<"Hello!">>),
    Question = user_message(<<"Hi!">>),

    Result = hayata_conversation:run(
        LLM,
        #{},
        [],
        Question,
        options()
    ),

    ?assertEqual(
        <<"Hello!">>,
        response_text(maps:get(response, Result))
    ),
    ?assertEqual(
        [Question, assistant_message(<<"Hello!">>)],
        maps:get(messages, Result)
    ),
    ?assertEqual(undefined, maps:get(conversation_error, Result)),
    ?assertEqual(1, maps:get(conversation_iterations, Result)).

run_preserves_original_history_test() ->
    FirstTurn = [
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>)
    ],
    SecondTurn = [
        user_message(<<"Second question">>),
        assistant_message(<<"Second answer">>)
    ],
    History = FirstTurn ++ SecondTurn,
    Question = user_message(<<"Third question">>),

    Result = hayata_conversation:run(
        text_llm(<<"Third answer">>),
        #{},
        History,
        Question,
        options(#{strategy => sliding_window, max_turns => 1})
    ),

    ?assertEqual(
        History ++ [
            Question,
            assistant_message(<<"Third answer">>)
        ],
        maps:get(messages, Result)
    ).

run_uses_sliding_window_for_llm_context_test() ->
    History = [
        user_message(<<"Old question">>),
        assistant_message(<<"Old answer">>),
        user_message(<<"Recent question">>),
        assistant_message(<<"Recent answer">>)
    ],
    Question = user_message(<<"New question">>),
    Parent = self(),

    LLM = fun(Request) ->
        Parent ! {llm_request, maps:get(messages, Request)},
        {ok, response(<<"New answer">>)}
    end,

    _Result = hayata_conversation:run(
        LLM,
        #{},
        History,
        Question,
        options(#{strategy => sliding_window, max_turns => 1})
    ),

    receive
        {llm_request, RequestMessages} ->
            ?assertEqual(
                [
                    user_message(<<"Recent question">>),
                    assistant_message(<<"Recent answer">>),
                    Question
                ],
                RequestMessages
            )
    after 1000 ->
        error(llm_request_not_received)
    end.

run_none_strategy_keeps_control_messages_test() ->
    System = system_message(<<"System instructions">>),
    Developer = developer_message(<<"Developer instructions">>),
    History = [
        System,
        user_message(<<"Old question">>),
        assistant_message(<<"Old answer">>),
        Developer
    ],
    Question = user_message(<<"New question">>),
    Parent = self(),

    LLM = fun(Request) ->
        Parent ! {llm_request, maps:get(messages, Request)},
        {ok, response(<<"New answer">>)}
    end,

    _Result = hayata_conversation:run(
        LLM,
        #{},
        History,
        Question,
        options(#{strategy => none})
    ),

    receive
        {llm_request, RequestMessages} ->
            ?assertEqual(
                [System, Developer, Question],
                RequestMessages
            )
    after 1000 ->
        error(llm_request_not_received)
    end.

run_adds_question_to_history_when_llm_fails_test() ->
    History = [
        user_message(<<"Previous question">>),
        assistant_message(<<"Previous answer">>)
    ],
    Question = user_message(<<"New question">>),
    LLM = fun(_Request) ->
        {error, provider_unavailable}
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        History,
        Question,
        options()
    ),

    ?assertEqual(
        History ++ [Question],
        maps:get(messages, Result)
    ),
    ?assertEqual(
        {llm_failed, provider_unavailable},
        maps:get(conversation_error, Result)
    ),
    ?assertEqual(undefined, maps:get(response, Result)).

run_preserves_previous_summary_when_summarization_fails_test() ->
    PreviousSummary = <<"Existing valid summary.">>,
    History = [
        user_message(<<"Old question">>),
        assistant_message(<<"Old answer">>),
        user_message(<<"Recent question">>),
        assistant_message(<<"Recent answer">>)
    ],
    Question = user_message(<<"New question">>),

    LLM = fun(_Request) ->
        {error, provider_unavailable}
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        History,
        Question,
        options(#{
            strategy => summarize,
            max_turns => 1,
            conversation_summary => PreviousSummary
        })
    ),

    ?assertEqual(
        PreviousSummary,
        maps:get(conversation_summary, Result)
    ),
    ?assertEqual(
        History ++ [Question],
        maps:get(messages, Result)
    ),
    ?assertEqual(
        {summarization_failed, provider_unavailable},
        maps:get(conversation_error, Result)
    ).

run_generates_incremental_summary_test() ->
    History = [
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>),
        user_message(<<"Second question">>),
        assistant_message(<<"Second answer">>)
    ],
    Question = user_message(<<"Third question">>),
    PreviousSummary = <<"Previous summary.">>,
    Parent = self(),

    LLM = fun(Request) ->
        Messages = maps:get(messages, Request),
        FirstMessage = hd(Messages),

        case maps:get(role, FirstMessage) of
            system ->
                Parent ! {summary_request, Messages},
                {ok, response(<<"Updated summary.">>)};
            _ ->
                Parent ! {conversation_request, Messages},
                {ok, response(<<"Third answer">>)}
        end
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        History,
        Question,
        options(#{
            strategy => summarize,
            max_turns => 1,
            conversation_summary => PreviousSummary
        })
    ),

    ?assertEqual(
        <<"Updated summary.">>,
        maps:get(conversation_summary, Result)
    ),

    receive
        {summary_request, SummaryMessages} ->
            ?assertEqual(system, maps:get(role, hd(SummaryMessages))),
            ?assert(
                lists:any(
                    fun(Message) ->
                        maps:get(role, Message) =:= developer
                    end,
                    SummaryMessages
                )
            )
    after 1000 ->
        error(summary_request_not_received)
    end,

    receive
        {conversation_request, ConversationMessages} ->
            ?assert(
                lists:any(
                    fun(Message) ->
                        case maps:get(role, Message) of
                            developer ->
                                true;
                            _ ->
                                false
                        end
                    end,
                    ConversationMessages
                )
            ),
            ?assertEqual(Question, lists:last(ConversationMessages))
    after 1000 ->
        error(conversation_request_not_received)
    end.

run_rejects_context_window_exceeded_test() ->
    Question = user_message(<<"A question that exceeds the budget.">>),

    Result = hayata_conversation:run(
        text_llm(<<"Answer">>),
        #{},
        [],
        Question,
        options(#{
            budget => #{
                context_window_tokens => 100,
                max_output_tokens => 90,
                safety_margin_tokens => 5
            }
        })
    ),

    ?assertMatch(
        {context_window_exceeded, _},
        maps:get(conversation_error, Result)
    ),
    ?assertEqual([Question], maps:get(messages, Result)),
    ?assertEqual(undefined, maps:get(response, Result)).

run_rejects_invalid_question_test() ->
    Result = hayata_conversation:run(
        text_llm(<<"Answer">>),
        #{},
        [],
        #{role => assistant, content => []},
        options()
    ),

    ?assertEqual(invalid_question, maps:get(conversation_error, Result)),
    ?assertEqual([], maps:get(messages, Result)).

run_rejects_invalid_options_test() ->
    Result = hayata_conversation:run(
        text_llm(<<"Answer">>),
        #{},
        [],
        user_message(<<"Question">>),
        options(#{strategy => unknown})
    ),

    ?assertEqual(invalid_options, maps:get(conversation_error, Result)).

run_rejects_invalid_budget_test() ->
    Result = hayata_conversation:run(
        text_llm(<<"Answer">>),
        #{},
        [],
        user_message(<<"Question">>),
        options(#{
            budget => #{
                context_window_tokens => 100,
                max_output_tokens => 100,
                safety_margin_tokens => 10
            }
        })
    ),

    ?assertEqual(invalid_budget, maps:get(conversation_error, Result)).

run_returns_token_budget_information_test() ->
    Result = hayata_conversation:run(
        text_llm(<<"Answer">>),
        #{},
        [],
        user_message(<<"Question">>),
        options()
    ),

    Budget = maps:get(conversation_budget, Result),

    ?assert(is_integer(maps:get(input_tokens, Budget))),
    ?assert(is_integer(maps:get(available_input_tokens, Budget))),
    ?assertEqual(estimated, maps:get(source, Budget)).

run_preserves_new_summary_when_budget_validation_fails_test() ->
    History = [
        user_message(<<"Old question">>),
        assistant_message(<<"Old answer">>),
        user_message(<<"Recent question">>),
        assistant_message(<<"Recent answer">>)
    ],
    Question = user_message(<<"New question">>),
    PreviousSummary = <<"Previous summary.">>,
    UpdatedSummary = binary:copy(<<"Updated summary ">>, 500),

    LLM = fun(Request) ->
        Messages = maps:get(messages, Request),

        case lists:any(
            fun(Message) ->
                maps:get(role, Message) =:= system
            end,
            Messages
        ) of
            true ->
                {ok, response(UpdatedSummary)};
            false ->
                error(unexpected_conversation_request)
        end
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        History,
        Question,
        options(#{
            strategy => summarize,
            max_turns => 1,
            conversation_summary => PreviousSummary,
            budget => #{
                context_window_tokens => 1000,
                max_output_tokens => 100,
                safety_margin_tokens => 50
            }
        })
    ),

    ?assertEqual(
        UpdatedSummary,
        maps:get(conversation_summary, Result)
    ),
    ?assertEqual(
        History ++ [Question],
        maps:get(messages, Result)
    ),
    ?assertMatch(
        {context_window_exceeded, _},
        maps:get(conversation_error, Result)
    ),
    ?assertEqual(undefined, maps:get(response, Result)).

run_does_not_append_malformed_user_question_test() ->
    Questions = [
        #{role => user},
        #{role => user, content => <<"Invalid content">>}
    ],

    lists:foreach(
        fun(Question) ->
            Result = hayata_conversation:run(
                text_llm(<<"Answer">>),
                #{},
                [],
                Question,
                options()
            ),

            ?assertEqual(
                invalid_question,
                maps:get(conversation_error, Result)
            ),
            ?assertEqual([], maps:get(messages, Result))
        end,
        Questions
    ).

run_rejects_invalid_conversation_summary_test() ->
    Result = hayata_conversation:run(
        text_llm(<<"Answer">>),
        #{},
        [],
        user_message(<<"Question">>),
        options(#{conversation_summary => #{invalid => summary}})
    ),

    ?assertEqual(
        invalid_options,
        maps:get(conversation_error, Result)
    ),
    ?assertEqual(
        [user_message(<<"Question">>)],
        maps:get(messages, Result)
    ).

run_preserves_summary_when_options_are_invalid_test() ->
    Summary = <<"Existing valid summary.">>,
    Question = user_message(<<"New question">>),

    Result = hayata_conversation:run(
        text_llm(<<"Answer">>),
        #{},
        [],
        Question,
        options(#{
            strategy => unknown,
            conversation_summary => Summary
        })
    ),

    ?assertEqual(
        invalid_options,
        maps:get(conversation_error, Result)
    ),
    ?assertEqual(
        Summary,
        maps:get(conversation_summary, Result)
    ),
    ?assertEqual(
        [Question],
        maps:get(messages, Result)
    ).

run_rejects_context_window_exceeded_by_tools_test() ->
    Question = user_message(<<"Question">>),
    Parent = self(),
    Tool = #{
        name => <<"search">>,
        description => binary:copy(<<"a">>, 300),
        parameters => #{
            type => object,
            properties => #{}
        },
        handler => fun(_Arguments) -> ok end
    },
    LLM = fun(_Request) ->
        Parent ! llm_was_called,
        {ok, response(<<"Answer">>)}
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        [],
        Question,
        options(#{
            tools => [Tool],
            budget => #{
                context_window_tokens => 100,
                max_output_tokens => 60,
                safety_margin_tokens => 10
            }
        })
    ),

    ?assertMatch(
        {context_window_exceeded, _},
        maps:get(conversation_error, Result)
    ),
    ?assertEqual([Question], maps:get(messages, Result)),
    ?assertEqual(undefined, maps:get(response, Result)),

    receive
        llm_was_called ->
            error(llm_should_not_have_been_called)
    after 0 ->
        ok
    end.

run_rejects_context_window_exceeded_after_tool_execution_test() ->
    Question = user_message(<<"Question">>),
    Parent = self(),

    Tool = #{
        name => <<"search">>,
        description => <<"Searches for information.">>,
        parameters => #{
            type => object,
            properties => #{}
        },
        handler => fun(_Arguments) ->
            {ok, #{result => binary:copy(<<"x">>, 4000)}}
        end
    },

    ToolCallResponse = #{
        message => #{
            role => assistant,
            content => [],
            tool_calls => [
                #{
                    id => <<"call_search">>,
                    name => <<"search">>,
                    arguments => #{}
                }
            ]
        },
        finish_reason => tool_calls
    },

    LLM = fun(_Request) ->
        Parent ! llm_was_called,
        {ok, ToolCallResponse}
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        [],
        Question,
        options(#{
            tools => [Tool],
            budget => #{
                context_window_tokens => 512,
                max_output_tokens => 128,
                safety_margin_tokens => 32
            }
        })
    ),

    ?assertMatch(
        {context_window_exceeded, _},
        maps:get(conversation_error, Result)
    ),
    ?assertEqual(undefined, maps:get(response, Result)),

    [Question, AssistantMessage, ToolMessage] =
        maps:get(messages, Result),

    ?assertEqual(assistant, maps:get(role, AssistantMessage)),
    ?assertEqual(tool, maps:get(role, ToolMessage)),
    ?assertEqual(
        <<"call_search">>,
        maps:get(tool_call_id, ToolMessage)
    ),

    receive
        llm_was_called ->
            ok
    after 1000 ->
        error(first_llm_call_not_received)
    end,

    receive
        llm_was_called ->
            error(second_llm_call_should_not_have_been_made)
    after 0 ->
        ok
    end.

run_updates_token_budget_after_tool_execution_test() ->
    Parent = self(),
    Question = user_message(<<"Search for information.">>),

    Tool = #{
        name => <<"search">>,
        description => <<"Searches for information.">>,
        parameters => #{
            type => object,
            properties => #{}
        },
        handler => fun(_Arguments) ->
            {ok, #{
                result => binary:copy(<<"tool result ">>, 100)
            }}
        end
    },

    ToolCallResponse = #{
        message => #{
            role => assistant,
            content => [],
            tool_calls => [
                #{
                    id => <<"call_search">>,
                    name => <<"search">>,
                    arguments => #{}
                }
            ]
        },
        finish_reason => tool_calls
    },

    LLM = fun(Request) ->
        case length(maps:get(messages, Request)) of
            1 ->
                {ok, ToolCallResponse};
            _ ->
                Parent ! {updated_request, Request},
                {ok, response(<<"Search completed.">>)}
        end
    end,

    Options = options(#{tools => [Tool]}),

    Result = hayata_conversation:run(
        LLM,
        #{},
        [],
        Question,
        Options
    ),

    receive
        {updated_request, UpdatedRequest} ->
            {ok, ExpectedBudget} = hayata_token_budget:validate(
                #{},
                UpdatedRequest,
                maps:get(budget, Options)
            ),

            ActualBudget = maps:get(conversation_budget, Result),

            ?assertEqual(ExpectedBudget, ActualBudget),
            ?assert(
                maps:get(input_tokens, ActualBudget) >
                    maps:get(input_tokens, initial_budget(
                        Question,
                        Tool,
                        Options
                    ))
            )
    after 1000 ->
        error(updated_request_not_received)
    end,

    ?assertEqual(undefined, maps:get(conversation_error, Result)),
    ?assertEqual(2, maps:get(conversation_iterations, Result)).


run_preserves_tool_trace_when_follow_up_llm_fails_test() ->
    Question = user_message(<<"Search for information.">>),

    Tool = #{
        name => <<"search">>,
        description => <<"Searches for information.">>,
        parameters => #{
            type => object,
            properties => #{}
        },
        handler => fun(_Arguments) ->
            {ok, #{result => <<"Information found.">>}}
        end
    },

    ToolCallResponse = #{
        message => #{
            role => assistant,
            content => [],
            tool_calls => [
                #{
                    id => <<"call_search">>,
                    name => <<"search">>,
                    arguments => #{}
                }
            ]
        },
        finish_reason => tool_calls
    },

    LLM = fun(Request) ->
        case length(maps:get(messages, Request)) of
            1 ->
                {ok, ToolCallResponse};
            _ ->
                {error, provider_unavailable}
        end
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        [],
        Question,
        options(#{tools => [Tool]})
    ),

    [Question, AssistantMessage, ToolMessage] =
        maps:get(messages, Result),

    ?assertEqual(assistant, maps:get(role, AssistantMessage)),
    ?assertEqual(tool, maps:get(role, ToolMessage)),
    ?assertEqual(
        <<"call_search">>,
        maps:get(tool_call_id, ToolMessage)
    ),
    ?assertEqual(
        {llm_failed, provider_unavailable},
        maps:get(conversation_error, Result)
    ),
    ?assertEqual(undefined, maps:get(response, Result)),
    ?assertEqual(2, maps:get(conversation_iterations, Result)),
    ?assert(is_map(maps:get(conversation_budget, Result))).

run_rejects_summarization_when_budget_is_exceeded_test() ->
    PreviousSummary = <<"Existing valid summary.">>,
    History = [
        user_message(<<"Old question">>),
        assistant_message(<<"Old answer">>),
        user_message(<<"Recent question">>),
        assistant_message(<<"Recent answer">>)
    ],
    Question = user_message(<<"New question">>),
    Parent = self(),

    LLM = fun(_Request) ->
        Parent ! llm_was_called,
        error(unexpected_llm_call)
    end,

    Result = hayata_conversation:run(
        LLM,
        #{},
        History,
        Question,
        options(#{
            strategy => summarize,
            max_turns => 1,
            conversation_summary => PreviousSummary,
            budget => #{
                context_window_tokens => 100,
                max_output_tokens => 50,
                safety_margin_tokens => 25
            }
        })
    ),

    ?assertEqual(
        PreviousSummary,
        maps:get(conversation_summary, Result)
    ),
    ?assertEqual(
        History ++ [Question],
        maps:get(messages, Result)
    ),
    ?assertMatch(
        {summarization_failed, {context_window_exceeded, _}},
        maps:get(conversation_error, Result)
    ),

    receive
        llm_was_called ->
            error(llm_should_not_have_been_called)
    after 0 ->
        ok
    end.

-spec options() -> map().
options() ->
    options(#{}).

-spec options(map()) -> map().
options(Overrides) ->
    maps:merge(
        #{
            strategy => sliding_window,
            max_turns => 10,
            budget => #{
                context_window_tokens => 128000,
                max_output_tokens => 8192,
                safety_margin_tokens => 1024
            },
            tools => [],
            max_tool_iterations => 5,
            summarization => #{}
        },
        Overrides
    ).

-spec text_llm(binary()) -> function().
text_llm(Text) ->
    fun(_Request) ->
        {ok, response(Text)}
    end.

-spec response(binary()) -> map().
response(Text) ->
    #{
        message => assistant_message(Text),
        finish_reason => stop
    }.

-spec response_text(map()) -> binary().
response_text(Response) ->
    Message = maps:get(message, Response),
    [Content] = maps:get(content, Message),
    maps:get(text, Content).

-spec user_message(binary()) -> map().
user_message(Text) ->
    #{
        role => user,
        content => [#{type => text, text => Text}]
    }.

-spec assistant_message(binary()) -> map().
assistant_message(Text) ->
    #{
        role => assistant,
        content => [#{type => text, text => Text}]
    }.

-spec system_message(binary()) -> map().
system_message(Text) ->
    #{
        role => system,
        content => [#{type => text, text => Text}]
    }.

-spec developer_message(binary()) -> map().
developer_message(Text) ->
    #{
        role => developer,
        content => [#{type => text, text => Text}]
    }.

initial_budget(Question, Tool, Options) ->
    {ok, Definitions} = hayata_tool:definitions([Tool]),
    Request = #{
        messages => [Question],
        tools => Definitions
    },

    {ok, BudgetResult} = hayata_token_budget:validate(
        #{},
        Request,
        maps:get(budget, Options)
    ),

    BudgetResult.
