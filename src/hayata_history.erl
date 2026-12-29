-module(hayata_history).

-export([
    select/3
]).

%% @doc Selects complete conversational turns according to a history strategy.
-spec select([map()], atom(), map()) ->
    {ok, #{
        messages := [map()],
        to_summarize := [map()]
    }} |
    {error, term()}.
select(Messages, Strategy, Options)
        when is_list(Messages), is_map(Options) ->
    case annotate_messages(Messages, 1, 0, [], #{}) of
        {ok, Entries, Turns, TurnCount} ->
            select_strategy(
                Entries,
                Turns,
                TurnCount,
                Strategy,
                Options
            );
        {error, Reason} ->
            {error, Reason}
    end;
select(_Messages, _Strategy, _Options) ->
    {error, invalid_history}.

-spec select_strategy(
    list(),
    map(),
    non_neg_integer(),
    atom(),
    map()
) -> {ok, map()} | {error, term()}.
select_strategy(Entries, _Turns, _TurnCount, none, _Options) ->
    Selected = select_entries(Entries, []),

    {ok, #{
        messages => Selected,
        to_summarize => []
    }};
select_strategy(Entries, Turns, TurnCount, Strategy, Options)
        when Strategy =:= sliding_window;
             Strategy =:= summarize ->
    case maps:get(max_turns, Options, undefined) of
        MaxTurns when is_integer(MaxTurns), MaxTurns >= 0 ->
            RetainedCount = min(MaxTurns, TurnCount),
            FirstRetained = TurnCount - RetainedCount + 1,
            RetainedTurns = turn_range(FirstRetained, TurnCount),
            OlderTurns = turn_range(1, FirstRetained - 1),
            Selected = select_entries(Entries, RetainedTurns),
            ToSummarize = messages_for_turns(Turns, OlderTurns),

            {ok, #{
                messages => Selected,
                to_summarize => summarize_messages(
                    Strategy,
                    ToSummarize
                )
            }};
        _Other ->
            {error, invalid_max_turns}
    end;
select_strategy(_Entries, _Turns, _TurnCount, _Strategy, _Options) ->
    {error, invalid_strategy}.

-spec select_entries(list(), [pos_integer()]) -> [map()].
select_entries(Entries, RetainedTurns) ->
    [
        Message
        || Entry <- Entries,
           Message <- [entry_message(Entry)],
           keep_entry(Entry, RetainedTurns)
    ].

-spec entry_message(tuple()) -> map().
entry_message({_Index, _Turn, Message}) ->
    Message.

-spec keep_entry(tuple(), [pos_integer()]) -> boolean().
keep_entry({_Index, control, _Message}, _RetainedTurns) ->
    true;
keep_entry({_Index, Turn, _Message}, RetainedTurns) ->
    lists:member(Turn, RetainedTurns).

-spec summarize_messages(atom(), [map()]) -> [map()].
summarize_messages(summarize, Messages) ->
    Messages;
summarize_messages(_Strategy, _Messages) ->
    [].

-spec turn_range(pos_integer(), integer()) -> [pos_integer()].
turn_range(First, Last) when First =< Last ->
    lists:seq(First, Last);
turn_range(_First, _Last) ->
    [].

-spec messages_for_turns(map(), [pos_integer()]) -> [map()].
messages_for_turns(Turns, TurnIds) ->
    lists:append([
        lists:reverse(maps:get(TurnId, Turns, []))
        || TurnId <- TurnIds
    ]).

-spec annotate_messages(
    [map()],
    pos_integer(),
    non_neg_integer(),
    list(),
    map()
) ->
    {ok, list(), map(), non_neg_integer()} |
    {error, invalid_history}.
annotate_messages(
    [#{role := Role} = Message | Rest],
    Index,
    Turn,
    Entries,
    Turns
) when Role =:= system; Role =:= developer ->
    annotate_messages(
        Rest,
        Index + 1,
        Turn,
        [{Index, control, Message} | Entries],
        Turns
    );
annotate_messages(
    [#{role := user} = Message | Rest],
    Index,
    Turn,
    Entries,
    Turns
) ->
    NextTurn = Turn + 1,
    UpdatedTurns = maps:put(
        NextTurn,
        [Message],
        Turns
    ),

    annotate_messages(
        Rest,
        Index + 1,
        NextTurn,
        [{Index, NextTurn, Message} | Entries],
        UpdatedTurns
    );
annotate_messages(
    [#{role := Role} = Message | Rest],
    Index,
    Turn,
    Entries,
    Turns
) when (Role =:= assistant orelse Role =:= tool), Turn > 0 ->
    UpdatedTurns = maps:update_with(
        Turn,
        fun(TurnMessages) -> [Message | TurnMessages] end,
        [Message],
        Turns
    ),

    annotate_messages(
        Rest,
        Index + 1,
        Turn,
        [{Index, Turn, Message} | Entries],
        UpdatedTurns
    );
annotate_messages([], _Index, _Turn, Entries, Turns) ->
    OrderedEntries = lists:reverse(Entries),
    OrderedTurns = maps:map(
        fun(_TurnId, TurnMessages) ->
            lists:reverse(TurnMessages)
        end,
        Turns
    ),

    case validate_turns(OrderedTurns, 1) of
        ok ->
            {ok, OrderedEntries, OrderedTurns, map_size(OrderedTurns)};
        {error, Reason} ->
            {error, Reason}
    end;
annotate_messages(_Messages, _Index, _Turn, _Entries, _Turns) ->
    {error, invalid_history}.

-spec validate_turns(map(), pos_integer()) ->
    ok | {error, invalid_tool_sequence}.
validate_turns(Turns, TurnId) when TurnId > map_size(Turns) ->
    ok;
validate_turns(Turns, TurnId) ->
    case validate_turn(maps:get(TurnId, Turns), []) of
        ok ->
            validate_turns(Turns, TurnId + 1);
        {error, Reason} ->
            {error, Reason}
    end.

-spec validate_turn([map()], [binary()]) ->
    ok | {error, invalid_tool_sequence | invalid_history}.
validate_turn([#{role := user} | Rest], []) ->
    validate_turn_messages(Rest, []);
validate_turn(_Messages, _PendingCalls) ->
    {error, invalid_history}.

-spec validate_turn_messages([map()], [binary()]) ->
    ok | {error, invalid_tool_sequence | invalid_history}.
validate_turn_messages(
    [#{role := assistant} = Message | Rest],
    PendingCalls
) ->
    case maps:get(tool_calls, Message, []) of
        [] when PendingCalls =:= [] ->
            validate_turn_messages(Rest, []);
        [] ->
            {error, invalid_tool_sequence};
        ToolCalls when is_list(ToolCalls), PendingCalls =:= [] ->
            case tool_call_ids(ToolCalls, []) of
                {ok, Ids} ->
                    validate_turn_messages(Rest, Ids);
                {error, Reason} ->
                    {error, Reason}
            end;
        _Other ->
            {error, invalid_tool_sequence}
    end;
validate_turn_messages(
    [#{role := tool, tool_call_id := Id} | Rest],
    PendingCalls
) when is_binary(Id), PendingCalls =/= [] ->
    case lists:member(Id, PendingCalls) of
        true ->
            validate_turn_messages(Rest, lists:delete(Id, PendingCalls));
        false ->
            {error, invalid_tool_sequence}
    end;
validate_turn_messages([#{role := tool} | _Rest], _PendingCalls) ->
    {error, invalid_tool_sequence};
validate_turn_messages([_Message | _Rest], _PendingCalls) ->
    {error, invalid_history};
validate_turn_messages([], []) ->
    ok;
validate_turn_messages([], _PendingCalls) ->
    {error, invalid_tool_sequence}.

-spec tool_call_ids([map()], [binary()]) ->
    {ok, [binary()]} | {error, invalid_tool_sequence}.
tool_call_ids(
    [#{id := Id} | Rest],
    Acc
) when is_binary(Id), byte_size(Id) > 0 ->
    case lists:member(Id, Acc) of
        true ->
            {error, invalid_tool_sequence};
        false ->
            tool_call_ids(Rest, [Id | Acc])
    end;
tool_call_ids([], Acc) ->
    {ok, Acc};
tool_call_ids(_ToolCalls, _Acc) ->
    {error, invalid_tool_sequence}.
