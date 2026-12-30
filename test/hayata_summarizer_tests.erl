-module(hayata_summarizer_tests).

-include_lib("eunit/include/eunit.hrl").

summarize_generates_initial_summary_test() ->
    LLM = fun(Request) ->
        ?assertEqual(2, length(maps:get(messages, Request))),
        {ok, response(<<"Hayata is an Erlang framework.">>)}
    end,

    {ok, Summary} = hayata_summarizer:summarize(
        LLM,
        undefined,
        [user_message(<<"What is Hayata?">>)]
    ),

    ?assertEqual(<<"Hayata is an Erlang framework.">>, Summary).

summarize_includes_previous_summary_test() ->
    Parent = self(),

    LLM = fun(Request) ->
        Parent ! {summarizer_request, Request},
        {ok, response(<<"Updated summary.">>)}
    end,

    {ok, Summary} = hayata_summarizer:summarize(
        LLM,
        <<"Previous summary.">>,
        [user_message(<<"New information.">>)]
    ),

    ?assertEqual(<<"Updated summary.">>, Summary),

    receive
        {summarizer_request, Request} ->
            [System, Developer, User] = maps:get(messages, Request),

            ?assertEqual(system, maps:get(role, System)),
            ?assertEqual(developer, maps:get(role, Developer)),
            ?assertEqual(user, maps:get(role, User)),

            [Content] = maps:get(content, Developer),
            ?assertEqual(
                <<"Previous conversation summary:\nPrevious summary.">>,
                maps:get(text, Content)
            )
    after 1000 ->
        error(summarizer_request_not_received)
    end.

summarize_preserves_previous_summary_on_llm_error_test() ->
    PreviousSummary = <<"Valid previous summary.">>,
    LLM = fun(_Request) ->
        {error, provider_unavailable}
    end,

    Result = hayata_summarizer:summarize(
        LLM,
        PreviousSummary,
        [user_message(<<"New information.">>)]
    ),

    ?assertEqual({error, provider_unavailable}, Result),
    ?assertEqual(<<"Valid previous summary.">>, PreviousSummary).

summarize_handles_llm_exception_test() ->
    LLM = fun(_Request) ->
        erlang:error(provider_crashed)
    end,

    ?assertEqual(
        {error, llm_call_failed},
        hayata_summarizer:summarize(
            LLM,
            undefined,
            [user_message(<<"Question">>)]
        )
    ).

summarize_rejects_invalid_response_test() ->
    InvalidResponses = [
        unexpected_response,
        {ok, #{}},
        {ok, #{
            message => #{
                role => user,
                content => []
            },
            finish_reason => stop
        }},
        {ok, #{
            message => #{
                role => assistant,
                content => []
            },
            finish_reason => stop
        }},
        {ok, #{
            message => #{
                role => assistant,
                content => [
                    #{type => text, text => <<"Partial summary">>}
                ],
                tool_calls => [#{id => <<"call_1">>}]
            },
            finish_reason => stop
        }},
        {ok, #{
            message => #{
                role => assistant,
                content => [
                    #{type => text, text => <<"Truncated summary">>}
                ]
            },
            finish_reason => length
        }}
    ],

    lists:foreach(
        fun(Response) ->
            LLM = fun(_Request) -> Response end,

            ?assertEqual(
                {error, invalid_llm_response},
                hayata_summarizer:summarize(
                    LLM,
                    undefined,
                    [user_message(<<"Question">>)]
                )
            )
        end,
        InvalidResponses
    ).

summarize_rejects_empty_summary_test() ->
    LLM = fun(_Request) ->
        {ok, response(<<>>)}
    end,

    ?assertEqual(
        {error, empty_summary},
        hayata_summarizer:summarize(
            LLM,
            undefined,
            [user_message(<<"Question">>)]
        )
    ).

summarize_returns_previous_summary_when_messages_are_empty_test() ->
    PreviousSummary = <<"Existing summary.">>,
    LLM = fun(_Request) ->
        error(llm_should_not_be_called)
    end,

    ?assertEqual(
        {ok, PreviousSummary},
        hayata_summarizer:summarize(
            LLM,
            PreviousSummary,
            []
        )
    ).

summarize_rejects_empty_input_test() ->
    LLM = fun(_Request) ->
        error(llm_should_not_be_called)
    end,

    ?assertEqual(
        {error, empty_input},
        hayata_summarizer:summarize(
            LLM,
            undefined,
            []
        )
    ).

summarize_supports_custom_system_prompt_test() ->
    Parent = self(),

    LLM = fun(Request) ->
        Parent ! {custom_prompt, maps:get(messages, Request)},
        {ok, response(<<"Summary">>)}
    end,

    {ok, _Summary} = hayata_summarizer:summarize(
        LLM,
        undefined,
        [user_message(<<"Question">>)],
        #{system_prompt => <<"Custom prompt">>}
    ),

    receive
        {custom_prompt, [System, _User]} ->
            [Content] = maps:get(content, System),
            ?assertEqual(
                <<"Custom prompt">>,
                maps:get(text, Content)
            )
    after 1000 ->
        error(custom_prompt_not_received)
    end.

summarize_rejects_request_exceeding_budget_test() ->
    LLM = fun(_Request) ->
        error(llm_should_not_be_called)
    end,

    Budget = #{
        context_window_tokens => 100,
        max_output_tokens => 50,
        safety_margin_tokens => 25
    },

    Result = hayata_summarizer:summarize(
        LLM,
        #{},
        undefined,
        [
            user_message(binary:copy(<<"Large message ">>, 100))
        ],
        #{},
        Budget
    ),

    ?assertMatch(
        {error, {
            context_window_exceeded,
            _
        }},
        Result
    ).

summarize_accepts_request_within_budget_test() ->
    Parent = self(),

    LLM = fun(Request) ->
        Parent ! {llm_request, Request},
        {ok, response(<<"Valid summary.">>)}
    end,

    Budget = #{
        context_window_tokens => 1000,
        max_output_tokens => 100,
        safety_margin_tokens => 50
    },

    Result = hayata_summarizer:summarize(
        LLM,
        #{},
        undefined,
        [user_message(<<"Small message">>)],
        #{},
        Budget
    ),

    ?assertEqual(
        {ok, <<"Valid summary.">>},
        Result
    ),

    receive
        {llm_request, Request} ->
            ?assertEqual(2, length(maps:get(messages, Request)))
    after 1000 ->
        error(llm_request_not_received)
    end.

-spec response(binary()) -> map().
response(Text) ->
    #{
        message => #{
            role => assistant,
            content => [
                #{type => text, text => Text}
            ]
        },
        finish_reason => stop
    }.

-spec user_message(binary()) -> map().
user_message(Text) ->
    #{
        role => user,
        content => [
            #{type => text, text => Text}
        ]
    }.
