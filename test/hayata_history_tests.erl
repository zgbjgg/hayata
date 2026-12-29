-module(hayata_history_tests).

-include_lib("eunit/include/eunit.hrl").

none_preserves_system_and_developer_messages_test() ->
    Messages = [
        system_message(<<"System instruction">>),
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>),
        developer_message(<<"Developer instruction">>),
        user_message(<<"Second question">>),
        assistant_message(<<"Second answer">>)
    ],

    {ok, Result} = hayata_history:select(Messages, none, #{}),

    ?assertEqual(
        [
            system_message(<<"System instruction">>),
            developer_message(<<"Developer instruction">>)
        ],
        maps:get(messages, Result)
    ),
    ?assertEqual([], maps:get(to_summarize, Result)).

sliding_window_keeps_last_complete_turns_test() ->
    Messages = [
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>),
        user_message(<<"Second question">>),
        assistant_message(<<"Second answer">>),
        user_message(<<"Third question">>),
        assistant_message(<<"Third answer">>)
    ],

    {ok, Result} = hayata_history:select(
        Messages,
        sliding_window,
        #{max_turns => 2}
    ),

    ?assertEqual(
        lists:nthtail(2, Messages),
        maps:get(messages, Result)
    ),
    ?assertEqual([], maps:get(to_summarize, Result)).

sliding_window_preserves_control_messages_test() ->
    System = system_message(<<"System instruction">>),
    Developer = developer_message(<<"Developer instruction">>),

    Messages = [
        System,
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>),
        Developer,
        user_message(<<"Second question">>),
        assistant_message(<<"Second answer">>)
    ],

    {ok, Result} = hayata_history:select(
        Messages,
        sliding_window,
        #{max_turns => 1}
    ),

    ?assertEqual(
        [
            System,
            Developer,
            user_message(<<"Second question">>),
            assistant_message(<<"Second answer">>)
        ],
        maps:get(messages, Result)
    ).

sliding_window_keeps_tool_sequence_complete_test() ->
    ToolCall = #{
        id => <<"call_123">>,
        name => <<"get_weather">>,
        arguments => #{city => <<"Puebla">>}
    },

    AssistantToolCall = #{
        role => assistant,
        content => [],
        tool_calls => [ToolCall]
    },

    ToolResult = #{
        role => tool,
        tool_call_id => <<"call_123">>,
        name => <<"get_weather">>,
        content => [
            #{type => text, text => <<"{\"temperature\":22}">>}
        ]
    },

    Messages = [
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>),
        user_message(<<"Second question">>),
        AssistantToolCall,
        ToolResult,
        assistant_message(<<"Second answer">>)
    ],

    {ok, Result} = hayata_history:select(
        Messages,
        sliding_window,
        #{max_turns => 1}
    ),

    ?assertEqual(
        lists:nthtail(2, Messages),
        maps:get(messages, Result)
    ).

summarize_returns_older_turns_separately_test() ->
    Messages = [
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>),
        user_message(<<"Second question">>),
        assistant_message(<<"Second answer">>),
        user_message(<<"Third question">>),
        assistant_message(<<"Third answer">>)
    ],

    {ok, Result} = hayata_history:select(
        Messages,
        summarize,
        #{max_turns => 1}
    ),

    ?assertEqual(
        lists:nthtail(4, Messages),
        maps:get(messages, Result)
    ),
    ?assertEqual(
        lists:sublist(Messages, 4),
        maps:get(to_summarize, Result)
    ).

summarize_preserves_control_messages_test() ->
    System = system_message(<<"System instruction">>),
    Developer = developer_message(<<"Developer instruction">>),

    Messages = [
        System,
        user_message(<<"First question">>),
        assistant_message(<<"First answer">>),
        Developer,
        user_message(<<"Second question">>),
        assistant_message(<<"Second answer">>)
    ],

    {ok, Result} = hayata_history:select(
        Messages,
        summarize,
        #{max_turns => 1}
    ),

    ?assertEqual(
        [System, Developer] ++ lists:nthtail(4, Messages),
        maps:get(messages, Result)
    ),
    ?assertEqual(
        [
            user_message(<<"First question">>),
            assistant_message(<<"First answer">>)
        ],
        maps:get(to_summarize, Result)
    ).

zero_max_turns_keeps_only_control_messages_test() ->
    System = system_message(<<"System instruction">>),

    Messages = [
        System,
        user_message(<<"Question">>),
        assistant_message(<<"Answer">>)
    ],

    {ok, Result} = hayata_history:select(
        Messages,
        sliding_window,
        #{max_turns => 0}
    ),

    ?assertEqual([System], maps:get(messages, Result)),
    ?assertEqual([], maps:get(to_summarize, Result)).

invalid_max_turns_test() ->
    ?assertEqual(
        {error, invalid_max_turns},
        hayata_history:select(
            [user_message(<<"Question">>)],
            sliding_window,
            #{max_turns => -1}
        )
    ).

invalid_strategy_test() ->
    ?assertEqual(
        {error, invalid_strategy},
        hayata_history:select([], unknown, #{})
    ).

rejects_incomplete_tool_sequence_test() ->
    Messages = [
        user_message(<<"Question">>),
        #{
            role => assistant,
            content => [],
            tool_calls => [
                #{
                    id => <<"call_123">>,
                    name => <<"get_weather">>,
                    arguments => #{}
                }
            ]
        }
    ],

    ?assertEqual(
        {error, invalid_tool_sequence},
        hayata_history:select(Messages, none, #{})
    ).

rejects_tool_result_without_tool_call_test() ->
    Messages = [
        user_message(<<"Question">>),
        #{
            role => tool,
            tool_call_id => <<"call_unknown">>,
            content => []
        }
    ],

    ?assertEqual(
        {error, invalid_tool_sequence},
        hayata_history:select(Messages, none, #{})
    ).

rejects_duplicate_tool_call_ids_test() ->
    Messages = [
        user_message(<<"Question">>),
        #{
            role => assistant,
            content => [],
            tool_calls => [
                #{
                    id => <<"call_123">>,
                    name => <<"first_tool">>,
                    arguments => #{}
                },
                #{
                    id => <<"call_123">>,
                    name => <<"second_tool">>,
                    arguments => #{}
                }
            ]
        }
    ],

    ?assertEqual(
        {error, invalid_tool_sequence},
        hayata_history:select(Messages, none, #{})
    ).

rejects_orphan_assistant_message_test() ->
    ?assertEqual(
        {error, invalid_history},
        hayata_history:select(
            [assistant_message(<<"Orphan answer">>)],
            none,
            #{}
        )
    ).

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
