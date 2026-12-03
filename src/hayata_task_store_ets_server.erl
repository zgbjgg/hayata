-module(hayata_task_store_ets_server).

-behaviour(gen_server).

-export([
    start/0,
    stop/0,
    call/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).

-record(state, {
    invocations,
    tasks
}).

-type checkpoint() :: map().

%% Public API

-spec start() -> {ok, pid()} | {error, term()}.
start() ->
    case gen_server:start(
        {local, ?SERVER},
        ?MODULE,
        [],
        []
    ) of
        {ok, Pid} ->
            {ok, Pid};
        {error, {already_started, Pid}} ->
            {error, {already_started, Pid}};
        {error, Reason} ->
            {error, Reason}
    end.

-spec stop() -> ok | {error, term()}.
stop() ->
    case whereis(?SERVER) of
        undefined ->
            {error, backend_not_started};
        _Pid ->
            try gen_server:call(?SERVER, stop, infinity) of
                Result ->
                    Result
            catch
                exit:_Reason ->
                    {error, backend_not_started}
            end
    end.

-spec call(term()) -> term().
call(Request) ->
    try gen_server:call(?SERVER, Request, infinity) of
        Result ->
            Result
    catch
        exit:_Reason ->
            {error, backend_not_started}
    end.

%% gen_server callbacks

init([]) ->
    Invocations = ets:new(
        hayata_ets_invocations,
        [set, private]
    ),
    Tasks = ets:new(
        hayata_ets_tasks,
        [set, private]
    ),
    {ok, #state{
        invocations = Invocations,
        tasks = Tasks
    }}.

handle_call(stop, _From, State) ->
    {stop, normal, ok, State};

handle_call(
    {create_invocation, AgentId, Checkpoint},
    _From,
    State
) when is_map(Checkpoint) ->
    Reply = create_invocation(
        AgentId,
        Checkpoint,
        State#state.invocations
    ),
    {reply, Reply, State};

handle_call(
    {create_invocation, _AgentId, _Checkpoint},
    _From,
    State
) ->
    {reply, {error, invalid_checkpoint}, State};

handle_call(
    {get_invocation, AgentId, InvocationId},
    _From,
    State
) ->
    Reply = get_checkpoint(
        State#state.invocations,
        {AgentId, InvocationId}
    ),
    {reply, Reply, State};

handle_call(
    {save_invocation, Checkpoint},
    _From,
    State
) when is_map(Checkpoint) ->
    Reply = save_invocation(
        Checkpoint,
        State#state.invocations
    ),
    {reply, Reply, State};

handle_call(
    {save_invocation, _Checkpoint},
    _From,
    State
) ->
    {reply, {error, invalid_checkpoint}, State};

handle_call(
    {get_active_invocation, AgentId},
    _From,
    State
) ->
    Reply = get_active_invocation(
        AgentId,
        State#state.invocations
    ),
    {reply, Reply, State};

handle_call(
    {get_task, Key},
    _From,
    State
) ->
    Reply = get_checkpoint(State#state.tasks, Key),
    {reply, Reply, State};

handle_call(
    {claim_task, Key, Metadata},
    _From,
    State
) when is_map(Metadata) ->
    Reply = claim_task(Key, Metadata, State#state.tasks),
    {reply, Reply, State};

handle_call(
    {claim_task, _Key, _Metadata},
    _From,
    State
) ->
    {reply, {error, invalid_metadata}, State};

handle_call(
    {save_task_result, Key, Result},
    _From,
    State
) ->
    Reply = save_task_result(
        Key,
        Result,
        State#state.tasks
    ),
    {reply, Reply, State};

handle_call(_Request, _From, State) ->
    {reply, {error, unsupported_request}, State}.

handle_cast(_Request, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVersion, State, _Extra) ->
    {ok, State}.

%% Invocation operations

-spec create_invocation(
    term(),
    checkpoint(),
    ets:tid()
) -> {ok, created | existing} | {error, term()}.
create_invocation(AgentId, Checkpoint, Table) ->
    case maps:find(invocation_id, Checkpoint) of
        {ok, InvocationId} ->
            Key = {AgentId, InvocationId},
            InitialCheckpoint = Checkpoint#{
                agent_id => AgentId,
                status => running,
                version => 1,
                updated_at => timestamp()
            },
            case ets:insert_new(
                Table,
                {Key, InitialCheckpoint}
            ) of
                true ->
                    {ok, created};
                false ->
                    {ok, existing}
            end;
        error ->
            {error, missing_invocation_id}
    end.

-spec save_invocation(checkpoint(), ets:tid()) ->
    ok | {error, term()}.
save_invocation(Checkpoint, Table) ->
    case {
        maps:find(agent_id, Checkpoint),
        maps:find(invocation_id, Checkpoint)
    } of
        {{ok, AgentId}, {ok, InvocationId}} ->
            Key = {AgentId, InvocationId},
            UpdatedCheckpoint = Checkpoint#{
                version => 1,
                updated_at => timestamp()
            },
            true = ets:insert(
                Table,
                {Key, UpdatedCheckpoint}
            ),
            ok;
        _ ->
            {error, missing_checkpoint_identity}
    end.

-spec get_active_invocation(term(), ets:tid()) ->
    {ok, checkpoint()} | {error, term()}.
get_active_invocation(AgentId, Table) ->
    Checkpoints = ets:foldl(
        fun
            ({{StoredAgentId, _InvocationId}, Checkpoint}, Acc)
                    when StoredAgentId =:= AgentId ->
                case maps:get(status, Checkpoint, undefined) of
                    running ->
                        [Checkpoint | Acc];
                    _ ->
                        Acc
                end;
            (_Entry, Acc) ->
                Acc
        end,
        [],
        Table
    ),
    case Checkpoints of
        [] ->
            {error, not_found};
        [First | Rest] ->
            {ok, latest_invocation(First, Rest)}
    end.

-spec latest_invocation(checkpoint(), [checkpoint()]) ->
    checkpoint().
latest_invocation(Checkpoint, []) ->
    Checkpoint;
latest_invocation(Checkpoint, [Next | Rest]) ->
    CurrentTimestamp = maps:get(updated_at, Checkpoint, 0),
    NextTimestamp = maps:get(updated_at, Next, 0),
    case NextTimestamp > CurrentTimestamp of
        true ->
            latest_invocation(Next, Rest);
        false ->
            latest_invocation(Checkpoint, Rest)
    end.

%% Task operations

-spec get_checkpoint(ets:tid(), term()) ->
    {ok, checkpoint()} | {error, not_found}.
get_checkpoint(Table, Key) ->
    case ets:lookup(Table, Key) of
        [{Key, Checkpoint}] ->
            {ok, Checkpoint};
        [] ->
            {error, not_found}
    end.

-spec claim_task(term(), map(), ets:tid()) ->
    {ok, execute | {completed, term()}} | {error, term()}.
claim_task(Key, Metadata, Table) ->
    case ets:lookup(Table, Key) of
        [] ->
            Timestamp = timestamp(),
            Checkpoint = Metadata#{
                status => running,
                started_at => Timestamp,
                updated_at => Timestamp,
                version => 1
            },
            true = ets:insert_new(Table, {Key, Checkpoint}),
            {ok, execute};
        [{Key, Checkpoint}] ->
            case maps:find(status, Checkpoint) of
                {ok, completed} ->
                    case maps:find(result, Checkpoint) of
                        {ok, Result} ->
                            {ok, {completed, Result}};
                        error ->
                            {error, task_execution_uncertain}
                    end;
                _ ->
                    {error, task_execution_uncertain}
            end
    end.

-spec save_task_result(term(), term(), ets:tid()) ->
    ok.
save_task_result(Key, Result, Table) ->
    Timestamp = timestamp(),
    ExistingCheckpoint = case ets:lookup(Table, Key) of
        [{Key, StoredCheckpoint}] ->
            StoredCheckpoint;
        [] ->
            #{}
    end,
    UpdatedCheckpoint = maps:merge(
        ExistingCheckpoint,
        #{
            status => completed,
            result => Result,
            completed_at => Timestamp,
            updated_at => Timestamp,
            version => 1
        }
    ),
    true = ets:insert(Table, {Key, UpdatedCheckpoint}),
    ok.

-spec timestamp() -> integer().
timestamp() ->
    erlang:system_time(millisecond).
