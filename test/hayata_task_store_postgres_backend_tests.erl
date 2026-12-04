-module(hayata_task_store_postgres_backend_tests).

-include_lib("eunit/include/eunit.hrl").

backend_contract_test_() ->
    hayata_task_store_backend_test_helper:tests(
        hayata_task_store_postgres,
        postgres_options()
    ).

postgres_server_recovers_after_crash_test() ->
    Options = postgres_options(),
    ok = hayata_task_store_postgres:init(Options),

    try
        Server = whereis(hayata_task_store_postgres_server),
        ?assert(is_pid(Server)),

        exit(Server, kill),

        wait_for_server_down(20),

        Result = hayata_task_store_postgres:get_task(
            {recovery_test, make_ref()}
        ),

        ?assertEqual({error, not_found}, Result),

        RecoveredServer = whereis(hayata_task_store_postgres_server),
        ?assert(is_pid(RecoveredServer)),
        ?assertNotEqual(Server, RecoveredServer),

        ?assertEqual(
            {error, not_found},
            hayata_task_store_postgres:get_task(
                {recovery_test, make_ref()}
            )
        )
    after
        hayata_task_store_postgres:terminate()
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

wait_for_server_down(0) ->
    erlang:error(postgres_server_did_not_stop);
wait_for_server_down(Attempts) ->
    case whereis(hayata_task_store_postgres_server) of
        undefined ->
            ok;
        _Pid ->
            timer:sleep(10),
            wait_for_server_down(Attempts - 1)
    end.
