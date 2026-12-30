-module(hayata_token_budget_tests).

-include_lib("eunit/include/eunit.hrl").

count_estimates_normalized_messages_test() ->
    Request = request(),

    {ok, Result} = hayata_token_budget:count(#{}, Request),

    ?assertEqual(estimated, maps:get(source, Result)),
    ?assert(maps:get(tokens, Result) > 0).

count_estimates_multimodal_content_test() ->
    Request = #{
        messages => [
            #{
                role => user,
                content => [
                    #{type => image, image_url => <<"image-reference">>}
                ]
            }
        ]
    },

    {ok, Result} = hayata_token_budget:count(#{}, Request),

    ?assertEqual(estimated, maps:get(source, Result)),
    ?assert(maps:get(tokens, Result) >= 1024).

count_rejects_invalid_request_test() ->
    ?assertEqual(
        {error, invalid_request},
        hayata_token_budget:count(#{}, #{messages => invalid})
    ).

validate_accepts_request_within_budget_test() ->
    Budget = #{
        context_window_tokens => 10000,
        max_output_tokens => 1000,
        safety_margin_tokens => 500
    },

    {ok, Result} = hayata_token_budget:validate(
        #{},
        request(),
        Budget
    ),

    ?assertEqual(estimated, maps:get(source, Result)),
    ?assertEqual(8500, maps:get(available_input_tokens, Result)),
    ?assert(maps:get(input_tokens, Result) =< 8500).

validate_rejects_request_exceeding_budget_test() ->
    Request = #{
        messages => [
            #{
                role => user,
                content => [
                    #{
                        type => text,
                        text => binary:copy(<<"a">>, 300)
                    }
                ]
            }
        ]
    },

    Budget = #{
        context_window_tokens => 100,
        max_output_tokens => 20,
        safety_margin_tokens => 10
    },

    ?assertMatch(
        {error, {context_window_exceeded, _}},
        hayata_token_budget:validate(#{}, Request, Budget)
    ).

validate_rejects_invalid_budget_test() ->
    InvalidBudgets = [
        #{},
        #{
            context_window_tokens => 100,
            max_output_tokens => 100,
            safety_margin_tokens => 0
        },
        #{
            context_window_tokens => 100,
            max_output_tokens => -1,
            safety_margin_tokens => 0
        },
        #{
            context_window_tokens => 100,
            max_output_tokens => 20,
            safety_margin_tokens => 80
        }
    ],

    lists:foreach(
        fun(Budget) ->
            ?assertEqual(
                {error, invalid_budget},
                hayata_token_budget:validate(
                    #{},
                    request(),
                    Budget
                )
            )
        end,
        InvalidBudgets
    ).

count_estimates_tool_definitions_test() ->
    Request = request(),
    Tools = [
        #{
            name => <<"search">>,
            description => binary:copy(<<"a">>, 300),
            parameters => #{
                type => object,
                properties => #{}
            }
        }
    ],

    {ok, WithoutTools} = hayata_token_budget:count(
        #{},
        Request
    ),
    {ok, WithTools} = hayata_token_budget:count(
        #{},
        Request#{tools => Tools}
    ),

    ?assert(
        maps:get(tokens, WithTools) >
        maps:get(tokens, WithoutTools)
    ).

-spec request() -> map().
request() ->
    #{
        model => <<"mock-model">>,
        messages => [
            #{
                role => user,
                content => [
                    #{
                        type => text,
                        text => <<"Hello Hayata!">>
                    }
                ]
            }
        ]
    }.
