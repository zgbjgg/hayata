
-module(hayata_task_store_mnesia_backend_tests).

-include_lib("eunit/include/eunit.hrl").

backend_contract_test_() ->
    hayata_task_store_backend_test_helper:tests(
        hayata_task_store_mnesia
    ).
