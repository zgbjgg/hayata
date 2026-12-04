
-module(hayata_task_store_postgres).

-behaviour(hayata_task_store_backend).

-export([
    init/1,
    terminate/0,
    create_invocation/2,
    get_invocation/2,
    save_invocation/1,
    get_active_invocation/1,
    get_task/1,
    claim_task/2,
    save_task_result/2
]).

%%%===================================================================
%%% Behaviour callbacks
%%%===================================================================

-spec init(map()) -> ok | {error, term()}.
init(Options) when is_map(Options) ->
    with_server_lock(
        fun() ->
            case start_server(Options) of
                ok ->
                    persistent_term:put(
                        {?MODULE, options},
                        Options
                    ),
                    ok;
                {error, Reason} ->
                    {error, {
                        postgres_backend_initialization_failed,
                        Reason
                    }}
            end
        end
    );
init(_Options) ->
    {error, invalid_postgres_options}.

-spec terminate() -> ok | {error, term()}.
terminate() ->
    with_server_lock(fun stop_server/0).

%%%===================================================================
%%% Invocation operations
%%%===================================================================

-spec create_invocation(term(), map()) ->
    {ok, created | existing} | {error, term()}.
create_invocation(AgentId, Checkpoint) ->
    call({create_invocation, AgentId, Checkpoint}).

-spec get_invocation(term(), term()) ->
    {ok, map()} | {error, term()}.
get_invocation(AgentId, InvocationId) ->
    call({get_invocation, AgentId, InvocationId}).

-spec save_invocation(map()) ->
    ok | {error, term()}.
save_invocation(Checkpoint) ->
    call({save_invocation, Checkpoint}).

-spec get_active_invocation(term()) ->
    {ok, map()} | {error, term()}.
get_active_invocation(AgentId) ->
    call({get_active_invocation, AgentId}).

%%%===================================================================
%%% Task operations
%%%===================================================================

-spec get_task(term()) ->
    {ok, map()} | {error, term()}.
get_task(Key) ->
    call({get_task, Key}).

-spec claim_task(term(), map()) ->
    {ok, execute | {completed, term()}} | {error, term()}.
claim_task(Key, Metadata) ->
    call({claim_task, Key, Metadata}).

-spec save_task_result(term(), term()) ->
    ok | {error, term()}.
save_task_result(Key, Result) ->
    call({save_task_result, Key, Result}).

%%%===================================================================
%%% Internal helpers
%%%===================================================================

call(Request) ->
    case ensure_server_started() of
        ok ->
            try hayata_task_store_postgres_server:call(Request) of
                Reply ->
                    Reply
            catch
                exit:Reason ->
                    %% Do not retry the operation: its transaction
                    %% may already have been committed.
                    recover_server(),
                    {error, {
                        postgres_server_unavailable,
                        Reason
                    }}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

ensure_server_started() ->
    case persistent_term:get({?MODULE, options}, undefined) of
        undefined ->
            {error, backend_not_initialized};
        Options ->
            with_server_lock(
                fun() ->
                    start_server(Options)
                end
            )
    end.

start_server(Options) ->
    case whereis(hayata_task_store_postgres_server) of
        Pid when is_pid(Pid) ->
            ok;
        undefined ->
            case hayata_task_store_postgres_server:start(Options) of
                {ok, _Pid} ->
                    ok;
                {error, {already_started, _Pid}} ->
                    ok;
                {error, Reason} ->
                    {error, Reason}
            end
    end.

recover_server() ->
    case persistent_term:get({?MODULE, options}, undefined) of
        undefined ->
            ok;
        Options ->
            with_server_lock(
                fun() ->
                    start_server(Options)
                end
            )
    end.

stop_server() ->
    persistent_term:erase({?MODULE, options}),
    case whereis(hayata_task_store_postgres_server) of
        undefined ->
            ok;
        _Pid ->
            try hayata_task_store_postgres_server:stop() of
                ok ->
                    ok
            catch
                exit:Reason ->
                    {error, {
                        postgres_server_stop_failed,
                        Reason
                    }}
            end
    end.

with_server_lock(Function) ->
    Lock = {{?MODULE, server_lifecycle}, self()},
    case global:trans(Lock, Function) of
        aborted ->
            {error, postgres_server_lock_failed};
        Result ->
            Result
    end.
