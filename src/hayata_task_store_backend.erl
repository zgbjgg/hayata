-module(hayata_task_store_backend).

%% Backend lifecycle.
-callback init(Options :: map()) ->
    ok | {error, term()}.

-callback terminate() ->
    ok.

%% Invocation checkpoints.
-callback create_invocation(
    AgentId :: term(),
    Checkpoint :: map()
) ->
    {ok, created | existing} | {error, term()}.

-callback get_invocation(
    AgentId :: term(),
    InvocationId :: term()
) ->
    {ok, map()} | {error, term()}.

-callback save_invocation(Checkpoint :: map()) ->
    ok | {error, term()}.

-callback get_active_invocation(AgentId :: term()) ->
    {ok, map()} | {error, term()}.

%% Task checkpoints.
-callback get_task(Key :: term()) ->
    {ok, map()} | {error, term()}.

-callback claim_task(
    Key :: term(),
    Metadata :: map()
) ->
    {ok, execute | {completed, term()}} | {error, term()}.

-callback save_task_result(
    Key :: term(),
    Result :: term()
) ->
    ok | {error, term()}.

-callback start_mode() -> eager | deferred.

-optional_callbacks([start_mode/0]).
