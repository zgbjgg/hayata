-module(hayata_task_store_ets).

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

-spec init(map()) -> ok | {error, term()}.
init(Options) when is_map(Options), map_size(Options) =:= 0 ->
    case hayata_task_store_ets_server:start() of
        {ok, _Pid} ->
            ok;
        {error, {already_started, _Pid}} ->
            ok;
        {error, Reason} ->
            {error, {ets_server_start_failed, Reason}}
    end;
init(_Options) ->
    {error, unsupported_options}.

-spec terminate() -> ok.
terminate() ->
    case hayata_task_store_ets_server:stop() of
        ok ->
            ok;
        {error, backend_not_started} ->
            ok;
        {error, Reason} ->
            {error, Reason}
    end.

-spec create_invocation(term(), map()) ->
    {ok, created | existing} | {error, term()}.
create_invocation(AgentId, Checkpoint) ->
    call({create_invocation, AgentId, Checkpoint}).

-spec get_invocation(term(), term()) ->
    {ok, map()} | {error, term()}.
get_invocation(AgentId, InvocationId) ->
    call({get_invocation, AgentId, InvocationId}).

-spec save_invocation(map()) -> ok | {error, term()}.
save_invocation(Checkpoint) ->
    call({save_invocation, Checkpoint}).

-spec get_active_invocation(term()) ->
    {ok, map()} | {error, term()}.
get_active_invocation(AgentId) ->
    call({get_active_invocation, AgentId}).

-spec get_task(term()) -> {ok, map()} | {error, term()}.
get_task(Key) ->
    call({get_task, Key}).

-spec claim_task(term(), map()) ->
    {ok, execute | {completed, term()}} | {error, term()}.
claim_task(Key, Metadata) ->
    call({claim_task, Key, Metadata}).

-spec save_task_result(term(), term()) -> ok | {error, term()}.
save_task_result(Key, Result) ->
    call({save_task_result, Key, Result}).

-spec call(term()) -> term().
call(Request) ->
    try hayata_task_store_ets_server:call(Request) of
        Result ->
            Result
    catch
        exit:_Reason ->
            {error, backend_not_started}
    end.
