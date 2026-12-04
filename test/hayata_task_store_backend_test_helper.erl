-module(hayata_task_store_backend_test_helper).

-include_lib("eunit/include/eunit.hrl").

-export([tests/1, tests/2]).

tests(Backend) ->
    tests(Backend, #{}).

tests(Backend, Options) ->
    {
        setup,
        fun() ->
            ok = Backend:init(Options),
            Backend
        end,
        fun(InitializedBackend) ->
            ok = InitializedBackend:terminate()
        end,
        fun(InitializedBackend) ->
            [
                ?_test(create_and_get_invocation(InitializedBackend)),
                ?_test(duplicate_invocation_preserves_original(InitializedBackend)),
                ?_test(save_and_get_invocation(InitializedBackend)),
                ?_test(get_missing_invocation(InitializedBackend)),
                ?_test(get_missing_task(InitializedBackend)),
                ?_test(get_active_invocation(InitializedBackend)),
                ?_test(get_active_invocation_ignores_completed(InitializedBackend)),
                ?_test(get_active_invocation_returns_latest(InitializedBackend)),
                ?_test(claim_task_and_detect_running(InitializedBackend)),
                ?_test(save_result_preserves_metadata(InitializedBackend)),
                ?_test(claim_completed_task_returns_result(InitializedBackend)),
                ?_test(concurrent_claim_has_single_winner(InitializedBackend))
            ]
        end
    }.

create_and_get_invocation(Backend) ->
    AgentId = make_ref(),
    InvocationId = make_ref(),
    Checkpoint = #{
        invocation_id => InvocationId,
        input => hello,
        state => #{counter => 1}
    },

    ?assertEqual(
        {ok, created},
        Backend:create_invocation(AgentId, Checkpoint)
    ),

    {ok, Stored} = Backend:get_invocation(AgentId, InvocationId),

    ?assertEqual(AgentId, maps:get(agent_id, Stored)),
    ?assertEqual(InvocationId, maps:get(invocation_id, Stored)),
    ?assertEqual(hello, maps:get(input, Stored)),
    ?assertEqual(running, maps:get(status, Stored)).

duplicate_invocation_preserves_original(Backend) ->
    AgentId = make_ref(),
    InvocationId = make_ref(),

    ?assertEqual(
        {ok, created},
        Backend:create_invocation(
            AgentId,
            #{invocation_id => InvocationId, input => original}
        )
    ),

    ?assertEqual(
        {ok, existing},
        Backend:create_invocation(
            AgentId,
            #{invocation_id => InvocationId, input => replacement}
        )
    ),

    {ok, Stored} = Backend:get_invocation(AgentId, InvocationId),
    ?assertEqual(original, maps:get(input, Stored)).

save_and_get_invocation(Backend) ->
    AgentId = make_ref(),
    InvocationId = make_ref(),

    {ok, created} = Backend:create_invocation(
        AgentId,
        #{invocation_id => InvocationId, state => #{}}
    ),

    Updated = #{
        agent_id => AgentId,
        invocation_id => InvocationId,
        status => running,
        state => #{counter => 10}
    },

    ?assertEqual(ok, Backend:save_invocation(Updated)),

    {ok, Stored} = Backend:get_invocation(AgentId, InvocationId),
    ?assertEqual(#{counter => 10}, maps:get(state, Stored)).

get_missing_invocation(Backend) ->
    ?assertEqual(
        {error, not_found},
        Backend:get_invocation(make_ref(), make_ref())
    ).

get_missing_task(Backend) ->
    ?assertEqual(
        {error, not_found},
        Backend:get_task(make_ref())
    ).

get_active_invocation(Backend) ->
    AgentId = make_ref(),
    InvocationId = make_ref(),

    {ok, created} = Backend:create_invocation(
        AgentId,
        #{invocation_id => InvocationId}
    ),

    {ok, Active} = Backend:get_active_invocation(AgentId),

    ?assertEqual(InvocationId, maps:get(invocation_id, Active)),
    ?assertEqual(running, maps:get(status, Active)).

get_active_invocation_ignores_completed(Backend) ->
    AgentId = make_ref(),
    InvocationId = make_ref(),

    {ok, created} = Backend:create_invocation(
        AgentId,
        #{invocation_id => InvocationId}
    ),

    {ok, Checkpoint} = Backend:get_invocation(AgentId, InvocationId),

    ok = Backend:save_invocation(
        Checkpoint#{status => completed}
    ),

    ?assertEqual(
        {error, not_found},
        Backend:get_active_invocation(AgentId)
    ).

get_active_invocation_returns_latest(Backend) ->
    AgentId = make_ref(),
    FirstId = make_ref(),
    SecondId = make_ref(),

    {ok, created} = Backend:create_invocation(
        AgentId,
        #{invocation_id => FirstId}
    ),

    timer:sleep(5),

    {ok, created} = Backend:create_invocation(
        AgentId,
        #{invocation_id => SecondId}
    ),

    {ok, Active} = Backend:get_active_invocation(AgentId),

    ?assertEqual(SecondId, maps:get(invocation_id, Active)).

claim_task_and_detect_running(Backend) ->
    Key = make_ref(),

    ?assertEqual(
        {ok, execute},
        Backend:claim_task(Key, #{input => hello})
    ),

    ?assertEqual(
        {error, task_execution_uncertain},
        Backend:claim_task(Key, #{input => hello})
    ).

save_result_preserves_metadata(Backend) ->
    Key = make_ref(),
    Metadata = #{
        agent_id => make_ref(),
        invocation_id => make_ref(),
        node_id => process_data,
        input => #{value => 42},
        custom_metadata => preserved
    },
    Result = {ok, #{value => 84}},

    ?assertEqual({ok, execute}, Backend:claim_task(Key, Metadata)),
    ?assertEqual(ok, Backend:save_task_result(Key, Result)),

    {ok, Stored} = Backend:get_task(Key),

    ?assertEqual(completed, maps:get(status, Stored)),
    ?assertEqual(Result, maps:get(result, Stored)),
    ?assertEqual(42, maps:get(value, maps:get(input, Stored))),
    ?assertEqual(preserved, maps:get(custom_metadata, Stored)),
    ?assert(maps:is_key(started_at, Stored)),
    ?assert(maps:is_key(completed_at, Stored)).

claim_completed_task_returns_result(Backend) ->
    Key = make_ref(),
    Result = {ok, completed},

    ?assertEqual(ok, Backend:save_task_result(Key, Result)),

    ?assertEqual(
        {ok, {completed, Result}},
        Backend:claim_task(Key, #{})
    ).

concurrent_claim_has_single_winner(Backend) ->
    Key = make_ref(),
    Parent = self(),
    Ref = make_ref(),
    WorkerCount = 8,

    _Workers = [
        spawn(fun() ->
            Result = Backend:claim_task(Key, #{worker => Index}),
            Parent ! {Ref, Result}
        end)
        || Index <- lists:seq(1, WorkerCount)
    ],

    Results = collect_results(Ref, WorkerCount, []),

    ?assertEqual(1, count_result({ok, execute}, Results)),
    ?assertEqual(
        WorkerCount - 1,
        count_result({error, task_execution_uncertain}, Results)
    ).

collect_results(_Ref, 0, Results) ->
    Results;
collect_results(Ref, Remaining, Results) ->
    receive
        {Ref, Result} ->
            collect_results(Ref, Remaining - 1, [Result | Results])
    after 5000 ->
        erlang:error({
            concurrent_claim_timeout,
            Remaining,
            Results
        })
    end.

count_result(Expected, Results) ->
    length([Result || Result <- Results, Result =:= Expected]).
