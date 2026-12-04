-module(hayata_task_store_postgres_backend_tests).

-include_lib("eunit/include/eunit.hrl").

backend_contract_test_() ->
    hayata_task_store_backend_test_helper:tests(
        hayata_task_store_postgres,
        postgres_options()
    ).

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
