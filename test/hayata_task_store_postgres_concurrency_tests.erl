-module(hayata_task_store_postgres_concurrency_tests).

-include_lib("eunit/include/eunit.hrl").

postgres_claim_and_save_concurrency_test() ->
    Options = postgres_options(),
    ok = hayata_task_store_postgres:init(Options),

    {ok, ConnectionA} = epgsql:connect(Options),
    {ok, ConnectionB} = epgsql:connect(Options),

    try
        lists:foreach(
            fun(_) ->
                assert_claim_save_race(
                    ConnectionA,
                    ConnectionB
                )
            end,
            lists:seq(1, 30)
        )
    after
        epgsql:close(ConnectionA),
        epgsql:close(ConnectionB),
        hayata_task_store_postgres:terminate()
    end.

assert_claim_save_race(ConnectionA, ConnectionB) ->
    Parent = self(),
    Ref = make_ref(),
    Key = {concurrency_test, Ref},
    Result = {completed_result, Ref},
    Metadata = #{
        agent_id => {agent, Ref},
        node_id => {node, Ref},
        custom_metadata => preserved
    },

    ClaimPid = spawn(fun() ->
        receive
            {run, Ref} ->
                Reply = hayata_task_store_postgres_server:
                    test_claim_task(
                        Key,
                        Metadata,
                        ConnectionA
                    ),
                Parent ! {Ref, claim, Reply}
        end
    end),

    SavePid = spawn(fun() ->
        receive
            {run, Ref} ->
                Reply = hayata_task_store_postgres_server:
                    test_save_task_result(
                        Key,
                        Result,
                        ConnectionB
                    ),
                Parent ! {Ref, save, Reply}
        end
    end),

    ClaimPid ! {run, Ref},
    SavePid ! {run, Ref},

    ClaimReply = await_result(Ref, claim),
    SaveReply = await_result(Ref, save),

    ?assertEqual(ok, SaveReply),

    case ClaimReply of
        {ok, execute} ->
            %% Claim inserted the running task first.
            %% Saving the result must preserve its metadata.
            ok;

        {ok, {completed, Result}} ->
            %% Saving the result inserted and completed
            %% the task before claim could acquire it.
            ok;

        Other ->
            ?assertEqual({ok, execute}, Other)
    end,

    {ok, Checkpoint} =
        hayata_task_store_postgres:get_task(Key),

    ?assertEqual(completed, maps:get(status, Checkpoint)),
    ?assertEqual(Result, maps:get(result, Checkpoint)),

    case ClaimReply of
        {ok, execute} ->
            ?assertEqual(
                maps:get(agent_id, Metadata),
                maps:get(agent_id, Checkpoint)
            ),
            ?assertEqual(
                maps:get(node_id, Metadata),
                maps:get(node_id, Checkpoint)
            ),
            ?assertEqual(
                preserved,
                maps:get(custom_metadata, Checkpoint)
            );

        {ok, {completed, Result}} ->
            ok
    end.

await_result(Ref, Operation) ->
    receive
        {Ref, Operation, Reply} ->
            Reply
    after 15000 ->
        erlang:error({
            postgres_concurrency_timeout,
            Operation
        })
    end.

postgres_options() ->
    #{
        host => env("PGHOST", "localhost"),
        port => list_to_integer(env("PGPORT", "5432")),
        username => env("PGUSER", "postgres"),
        password => env("PGPASSWORD", "postgres"),
        database => env("PGDATABASE", "hayata"),
        ssl => false
    }.

env(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        Value -> Value
    end.
