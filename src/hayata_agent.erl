-module(hayata_agent).

-behaviour(gen_server).

-export([
    start_link/1,
    run/2,
    run/3,
    get_state/1,
    get_info/1,
    get_result/1,
    stop/1,
    recover/1,
    resume/3
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-ifdef(TEST).
-export([validate_conversation_config/1]).
-endif.

-record(agent_state, {
    id,
    status = ready,
    initial_state = #{},
    state = #{},
    nodes = #{},
    node_sup_pid,
    supervisor_pid,
    decision_policy,
    max_steps,
    current_step = 0,
    invocation_id = undefined,
    subscription_pid = undefined,
    invocation_input = undefined,
    active_execution = undefined,
    result = undefined,
    last_error = undefined,
    execution_timeout = 30000,
    timeout_ref = undefined,
    invocation_start_time = undefined,
    parallel_results = undefined,
    execution_starter = fun hayata_node:start_execution/6,
    stream_enabled = false,
    stream_sequence = 0,
    llm_config = undefined,
    conversation_memory = false,
    conversation_config = undefined,
    rag_function = undefined,
    pending_intervention = undefined,
    pending_interventions = #{}
}).

-type config() :: #{
    id := term(),
    nodes := #{atom() => function()},
    node_sup_pid := pid(),
    decision_policy => function(),
    state => map(),
    max_steps => pos_integer(),
    conversation_memory => boolean(),
    conversation => map()
}.

%% @doc Starts an agent coordinator.
-spec start_link(config()) -> gen_server:start_ret().
start_link(Config) ->
    gen_server:start_link(?MODULE, Config, []).

%% @doc Starts an asynchronous agent invocation.
-spec run(gen_server:server_ref(), term()) ->
    {ok, reference()} | {error, term()}.
run(Agent, Input) ->
    gen_server:call(Agent, {run, Input, undefined, false}, 5000).

%% @doc Starts an asynchronous agent invocation with subscription options.
-spec run(gen_server:server_ref(), term(), map()) ->
    {ok, reference()} | {error, term()}.
run(Agent, Input, Options) when is_map(Options) ->
    case validate_run_options(Options) of
        {ok, SubscriptionPid, StreamEnabled} ->
            gen_server:call(
                Agent,
                {run, Input, SubscriptionPid, StreamEnabled},
                5000
            );
        {error, Reason} ->
            {error, Reason}
    end;
run(_Agent, _Input, _Options) ->
    {error, invalid_run_options}.

%% @doc Returns the current agent context.
-spec get_state(gen_server:server_ref()) -> map().
get_state(Agent) ->
    gen_server:call(Agent, get_state).

%% @doc Returns operational information about the agent.
-spec get_info(gen_server:server_ref()) -> map().
get_info(Agent) ->
    gen_server:call(Agent, get_info).

%% @doc Returns the final result, if available.
-spec get_result(gen_server:server_ref()) ->
    {ok, term()} | {error, term()}.
get_result(Agent) ->
    gen_server:call(Agent, get_result).

%% @doc Stops the agent and its complete supervision tree.
-spec stop(gen_server:server_ref()) -> ok | {error, term()}.
stop(Agent) ->
    case gen_server:call(Agent, get_supervisor_pid) of
        {ok, SupPid} ->
            gen_server:stop(SupPid, normal, 5000);
        {error, Reason} ->
            {error, Reason}
    end.

%% @doc Resumes recovery of a persisted individual node execution.
-spec recover(gen_server:server_ref()) ->
    {ok, reference()} | {error, term()}.
recover(Agent) ->
    gen_server:call(Agent, recover, 5000).

%% @doc Resumes an invocation after a human intervention.
-spec resume(gen_server:server_ref(), term(), term()) ->
    {ok, reference()} | {error, term()}.
resume(Agent, InterventionId, Response) ->
    gen_server:call(Agent, {resume, InterventionId, Response}, 5000).

%% Internal function (not documented).
-spec init(config()) -> {ok, #agent_state{}} | {stop, term()}.
init(Config) ->
    case validate_config(Config) of
        ok ->
            InitialState = maps:get(state, Config, #{}),
            State = #agent_state{
                id = maps:get(id, Config),
                initial_state = InitialState,
                state = InitialState,
                nodes = maps:get(nodes, Config),
                node_sup_pid = maps:get(node_sup_pid, Config),
                supervisor_pid = maps:get(supervisor_pid, Config),
                decision_policy = maps:get(
                    decision_policy,
                    Config,
                    fun default_decision_policy/1
                ),
                max_steps = maps:get(max_steps, Config, 10),
                execution_timeout = maps:get(execution_timeout, Config, 30000),
                execution_starter = maps:get(
                    execution_starter,
                    Config,
                    fun hayata_node:start_execution/6
                ),
                llm_config = maps:get(llm, Config, undefined),
                conversation_memory = maps:get(conversation_memory, Config, false),
                conversation_config = maps:get(conversation, Config, undefined),
                rag_function = build_rag_function(maps:get(rag_config, Config, undefined))
            },
            {ok, restore_invocation_state(State)};
        {error, Reason} ->
            {stop, Reason}
    end.

%% Internal function (not documented).
-spec handle_call(term(), gen_server:from(), #agent_state{}) ->
    {reply, term(), #agent_state{}} |
    {stop, term(), term(), #agent_state{}}.
handle_call({run, _Input, _SubscriptionPid, _StreamEnabled}, _From,
    #agent_state{status = waiting_for_input} = State) ->
    {reply, {error, intervention_pending}, State};
handle_call({run, _Input, _SubscriptionPid, _StreamEnabled}, _From,
    #agent_state{pending_interventions = Pending} = State)
        when map_size(Pending) > 0 ->
    {reply, {error, intervention_pending}, State};
handle_call({run, _Input, _SubscriptionPid, _StreamEnabled}, _From, #agent_state{status = running} = State) ->
    {reply, {error, already_running}, State};
handle_call({run, _Input, _SubscriptionPid, _StreamEnabled}, _From, #agent_state{status = recovery_required} = State) ->
    {reply, {error, recovery_required}, State};
handle_call({run, Input, SubscriptionPid, StreamEnabled}, _From, State) ->
    case prepare_invocation(State) of
        ok ->
            InvocationId = make_ref(),
            InvocationStartTime = erlang:monotonic_time(),
            NewState = State#agent_state{
                status = running,
                state = invocation_initial_state(State),
                current_step = 0,
                invocation_id = InvocationId,
                subscription_pid = SubscriptionPid,
                invocation_input = Input,
                active_execution = undefined,
                result = undefined,
                last_error = undefined,
                timeout_ref = undefined,
                invocation_start_time = InvocationStartTime,
                parallel_results = undefined,
                pending_intervention = undefined,
                pending_interventions = #{},
                stream_enabled = StreamEnabled,
                stream_sequence = 0
            },
            case create_invocation_checkpoint(NewState) of
                ok ->
                    start_persisted_invocation(NewState);
                {error, Reason} ->
                    {reply, {error, Reason}, State}
            end;
        {error, Reason} ->
            {reply, {error, Reason}, State}
    end;
handle_call({resume, InterventionId, Response}, _From, State) ->
    resume_intervention(InterventionId, Response, State);
handle_call(get_state, _From, State) ->
    {reply, State#agent_state.state, State};
handle_call(get_info, _From, State) ->
    Info = #{
        id => State#agent_state.id,
        status => State#agent_state.status,
        current_step => State#agent_state.current_step,
        max_steps => State#agent_state.max_steps,
        invocation_id => State#agent_state.invocation_id,
        active_execution => State#agent_state.active_execution,
        last_error => State#agent_state.last_error,
        recovery_tasks => inspect_recovery_tasks(State),
        pending_intervention => State#agent_state.pending_intervention,
        pending_interventions => State#agent_state.pending_interventions
    },
    {reply, Info, State};
handle_call(get_result, _From, #agent_state{status = completed, result = Result} = State) ->
    {reply, {ok, Result}, State};
handle_call(get_result, _From, #agent_state{status = {error, Reason}} = State) ->
    {reply, {error, Reason}, State};
handle_call(get_result, _From, State) ->
    {reply, {error, no_result}, State};
handle_call(get_supervisor_pid, _From, State) ->
    {reply, {ok, State#agent_state.supervisor_pid}, State};
handle_call(recover, _From,
    #agent_state{
        status = recovery_required,
        active_execution = #{
            type := parallel
        } = ActiveExecution
    } = State
) ->
    recover_parallel_execution(ActiveExecution, State);
handle_call(recover, _From,
    #agent_state{
        status = recovery_required,
        active_execution = #{
            node_id := NodeId,
            execution_id := ExecutionId,
            node_input := NodeInput
        }
    } = State
) ->
    recover_node_execution(
        NodeId,
        ExecutionId,
        NodeInput,
        State
    );
handle_call(recover, _From, State) ->
    {reply, {error, recovery_not_required}, State};
handle_call(
    {
        hayata_node_partial_result,
        InvocationId,
        NodeId,
        ExecutionId,
        EdgeId,
        PartialResult
    },
    _From,
    #agent_state{
        status = Status,
        invocation_id = InvocationId,
        stream_enabled = true
    } = State
) when
    (Status =:= running orelse Status =:= waiting_for_input),
    is_map(PartialResult) ->
    case active_node_execution(
        NodeId,
        ExecutionId,
        State#agent_state.active_execution
    ) of
        true ->
            UpdatedState = emit_stream_event(
                State,
                node_partial_result,
                #{
                    node_id => NodeId,
                    execution_id => ExecutionId,
                    edge_id => EdgeId,
                    result => PartialResult
                }
            ),
            {reply, ok, UpdatedState};
        false ->
            {reply, {error, stale_execution}, State}
    end;
handle_call(
    {hayata_node_partial_result, _InvocationId, _NodeId,
     _ExecutionId, _EdgeId, _PartialResult},
    _From,
    State
) ->
    {reply, {error, stale_execution}, State};
handle_call(
    {hayata_llm_stream_event, InvocationId, NodeId, ExecutionId, Event},
    _From,
    #agent_state{
        status = Status,
        invocation_id = InvocationId,
        stream_enabled = true
    } = State
) when Status =:= running; Status =:= waiting_for_input ->
    case active_node_execution(
        NodeId,
        ExecutionId,
        State#agent_state.active_execution
    ) of
        true ->
            case public_llm_event(Event, NodeId) of
                {ok, Type, Data} ->
                    UpdatedState = emit_stream_event(
                        State,
                        Type,
                        Data
                    ),
                    {reply, ok, UpdatedState};
                {error, Reason} ->
                    {reply, {error, Reason}, State}
            end;
        false ->
            {reply, {error, stale_execution}, State}
    end;
handle_call(
    {hayata_llm_stream_event, _InvocationId, _NodeId, _ExecutionId, _Event},
    _From,
    State
) ->
    {reply, {error, stale_execution}, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unsupported_request}, State}.

%% Internal function (not documented).
-spec handle_cast(term(), #agent_state{}) -> {noreply, #agent_state{}}.
handle_cast(_Request, State) ->
    {noreply, State}.

%% Internal function (not documented).
-spec handle_info(term(), #agent_state{}) ->
    {noreply, #agent_state{}}.
handle_info(
    {hayata_node_execution, NodeId, ExecutionId, FinalResult},
    #agent_state{
        status = Status,
        active_execution = #{
            type := parallel,
            pending := Pending
        } = Transition
    } = State
) when Status =:= running; Status =:= waiting_for_input ->
    case maps:find(NodeId, Pending) of
        {ok, ExecutionId} ->
            case extract_node_updates(FinalResult) of
                {ok, Updates} ->
                    Remaining = maps:remove(NodeId, Pending),
                    Results = maps:put(
                        NodeId,
                        Updates,
                        maps:get(results, Transition)
                    ),
                    UpdatedTransition = Transition#{
                        pending => Remaining,
                        results => Results
                    },
                    CompletedState = emit_stream_event(
                        State,
                        node_completed,
                        #{
                            node_id => NodeId,
                            execution_id => ExecutionId
                        }
                    ),
                    persist_parallel_result(
                        UpdatedTransition,
                        Remaining,
                        Results,
                        Transition,
                        CompletedState
                    );
                {interrupt, Request} ->
                    Remaining = maps:remove(NodeId, Pending),
                    BranchNodeInput = maps:get(
                        NodeId,
                        maps:get(node_inputs, Transition, #{}),
                        maps:get(node_input, Transition)
                    ),
                    Suspended = maps:put(
                        NodeId,
                        #{
                            execution_id => ExecutionId,
                            node_input => BranchNodeInput
                        },
                        maps:get(suspended, Transition, #{})
                    ),
                    UpdatedTransition = Transition#{
                        pending => Remaining,
                        suspended => Suspended
                    },
                    InterventionId = {
                        State#agent_state.invocation_id,
                        State#agent_state.current_step,
                        NodeId
                    },
                    Intervention = #{
                        intervention_id => InterventionId,
                        node_id => NodeId,
                        execution_id => ExecutionId,
                        node_input => BranchNodeInput,
                        request => Request
                    },
                    PendingInterventions = maps:put(
                        InterventionId,
                        Intervention,
                        State#agent_state.pending_interventions
                    ),
                    WaitingBase = State#agent_state{
                        status = waiting_for_input,
                        active_execution = UpdatedTransition,
                        pending_intervention = first_pending_intervention(
                            PendingInterventions
                        ),
                        pending_interventions = PendingInterventions
                    },
                    WaitingState = case map_size(Remaining) of
                        0 ->
                            cancel_invocation_timeout(WaitingBase);
                        _ ->
                            WaitingBase
                    end,
                    case persist_invocation_checkpoint(WaitingState) of
                        ok ->
                            telemetry:execute(
                                [
                                    hayata,
                                    agent,
                                    human_intervention,
                                    required
                                ],
                                #{},
                                #{
                                    agent_id => WaitingState#agent_state.id,
                                    invocation_id =>
                                        WaitingState#agent_state.invocation_id,
                                    intervention_id => InterventionId,
                                    node_id => NodeId
                                }
                            ),
                            EventState = emit_stream_event(
                                WaitingState,
                                human_intervention_required,
                                Intervention
                            ),
                            {noreply, EventState};
                        {error, Reason} ->
                            FailedState = fail_invocation(
                                Reason,
                                WaitingState
                            ),
                            {noreply, FailedState}
                    end;
                {error, Reason} ->
                    FailedState = fail_invocation(Reason, State),
                    _ = persist_invocation_checkpoint(FailedState),
                    {noreply, FailedState}
            end;
        _ ->
            {noreply, State}
    end;
handle_info(
    {hayata_node_execution, NodeId, ExecutionId, FinalResult},
    #agent_state{
        status = running,
        active_execution = #{
            node_id := NodeId,
            execution_id := ExecutionId
        }
    } = State
) ->
    case apply_node_result(FinalResult, State) of
        {ok, UpdatedState} ->
            CompletedState = emit_stream_event(
                UpdatedState,
                node_completed,
                #{
                    node_id => NodeId,
                    execution_id => ExecutionId
                }
            ),

            case persist_invocation_checkpoint(CompletedState) of
                ok ->
                    case evaluate_policy(CompletedState) of
                        {ok, NextState} ->
                            {noreply, NextState};
                        {error, _Reason, NextState} ->
                            {noreply, NextState}
                    end;
                {error, Reason} ->
                    FailedState = fail_invocation(Reason, CompletedState),
                    _ = persist_invocation_checkpoint(FailedState),
                    {noreply, FailedState}
            end;
        {interrupt, Intervention, UpdatedState} ->
            WaitingState = cancel_invocation_timeout(UpdatedState),
            case persist_invocation_checkpoint(WaitingState) of
                ok ->
                    telemetry:execute(
                        [hayata, agent, human_intervention, required],
                        #{},
                        #{
                            agent_id => WaitingState#agent_state.id,
                            invocation_id => WaitingState#agent_state.invocation_id,
                            intervention_id => maps:get(
                                intervention_id,
                                Intervention
                            ),
                            node_id => NodeId
                        }
                    ),
                    EventState = emit_stream_event(
                        WaitingState,
                        human_intervention_required,
                        Intervention
                    ),
                    {noreply, EventState};
                {error, Reason} ->
                    FailedState = fail_invocation(Reason, WaitingState),
                    {noreply, FailedState}
            end;
        {error, Reason, UpdatedState} ->
            FailedState = fail_invocation(Reason, UpdatedState),
            _ = persist_invocation_checkpoint(FailedState),
            {noreply, FailedState}
    end;
handle_info(
    {hayata_node_execution, _NodeId, _ExecutionId, _FinalResult},
    State
) ->
    %% Ignore notifications from old or already completed executions.
    {noreply, State};
handle_info(
    {invocation_timeout, InvocationId},
    #agent_state{
        status = Status,
        invocation_id = InvocationId,
        timeout_ref = TimeoutRef
    } = State
) when
    (Status =:= running orelse Status =:= waiting_for_input),
    TimeoutRef =/= undefined ->
    Reason = timeout,
    TimedOutState = State#agent_state{
        timeout_ref = undefined
    },
    CancelledState = cancel_active_execution(TimedOutState),
    {noreply, fail_invocation(Reason, CancelledState)};
handle_info(_Info, State) ->
    {noreply, State}.

%% Internal function (not documented).
-spec terminate(term(), #agent_state{}) -> ok.
terminate(_Reason, _State) ->
    ok.

%% Internal function (not documented).
-spec code_change(term(), #agent_state{}, term()) ->
    {ok, #agent_state{}}.
code_change(_OldVersion, State, _Extra) ->
    {ok, State}.

-spec validate_config(term()) -> ok | {error, term()}.
validate_config(Config) when is_map(Config) ->
    case {
        maps:find(id, Config),
        maps:find(nodes, Config),
        maps:find(node_sup_pid, Config),
        maps:find(supervisor_pid, Config),
        maps:find(decision_policy, Config),
        maps:find(max_steps, Config),
        maps:find(state, Config),
        maps:find(execution_timeout, Config)
    } of
        {{ok, _Id}, {ok, Nodes}, {ok, NodeSupPid}, {ok, SupervisorPid},
         {ok, Policy}, {ok, MaxSteps}, {ok, InitialState}, {ok, ExecutionTime}}
                when is_map(Nodes),
                     is_pid(NodeSupPid),
                     is_pid(SupervisorPid),
                     is_function(Policy, 1),
                     is_integer(MaxSteps),
                     MaxSteps > 0,
                     is_map(InitialState),
                     ExecutionTime > 0 ->
            validate_agent_config(Config, Nodes);
        {{ok, _Id}, {ok, Nodes}, {ok, NodeSupPid}, {ok, SupervisorPid},
         error, error, error, error}
                when is_map(Nodes), is_pid(NodeSupPid), is_pid(SupervisorPid) ->
            validate_agent_config(Config, Nodes);
        _ ->
            {error, invalid_config}
    end;
validate_config(_Config) ->
    {error, invalid_config}.

-spec validate_node_catalog(map() | [{term(), term()}]) ->
    ok | {error, term()}.
validate_node_catalog(Nodes) when is_map(Nodes), map_size(Nodes) > 0 ->
    validate_node_catalog(maps:to_list(Nodes));
validate_node_catalog(Nodes) when is_map(Nodes) ->
    {error, empty_node_catalog};
validate_node_catalog([]) ->
    ok;
validate_node_catalog([{NodeId, NodeFun} | Rest])
        when is_atom(NodeId), is_function(NodeFun, 1) ->
    validate_node_catalog(Rest);
validate_node_catalog([{NodeId, _NodeFun} | _Rest]) ->
    {error, {invalid_node_definition, NodeId}}.

validate_agent_config(Config, Nodes) ->
    case validate_node_catalog(Nodes) of
        ok ->
            case validate_conversation_memory(Config) of
                ok ->
                    case validate_conversation_config(Config) of
                        ok ->
                            case validate_llm_config(Config) of
                                ok ->
                                    validate_rag_config(Config);
                                {error, _Reason} = Error ->
                                    Error
                            end;
                        {error, _Reason} = Error ->
                            Error
                    end;
                {error, _Reason} = Error ->
                    Error
            end;
        {error, _Reason} = Error ->
            Error
    end.

-spec validate_conversation_memory(map()) -> ok | {error, term()}.
validate_conversation_memory(Config) ->
    case maps:get(conversation_memory, Config, false) of
        true ->
            ok;
        false ->
            ok;
        _ ->
            {error, invalid_conversation_memory}
    end.

-spec validate_llm_config(map()) -> ok | {error, term()}.
validate_llm_config(Config) ->
    case maps:find(llm, Config) of
        error ->
            ok;
        {ok, undefined} ->
            ok;
        {ok, LLMConfig} ->
            case hayata_llm:validate_config(LLMConfig) of
                ok ->
                    ok;
                {error, Reason} ->
                    {error, {invalid_llm_config, Reason}}
            end
    end.

-spec validate_conversation_config(map()) -> ok | {error, term()}.
validate_conversation_config(Config) ->
    case maps:find(conversation, Config) of
        error ->
            ok;
        {ok, ConversationConfig} when is_map(ConversationConfig) ->
            case hayata_conversation:validate_options(ConversationConfig) of
                ok ->
                    validate_conversation_budget(ConversationConfig);
                {error, Reason} ->
                    {error, {invalid_conversation_config, Reason}}
            end;
        {ok, _ConversationConfig} ->
            {error, invalid_conversation_config}
    end.

-spec prepare_invocation(#agent_state{}) -> ok | {error, term()}.
prepare_invocation(#agent_state{status = ready}) ->
    ok;
prepare_invocation(#agent_state{status = completed} = State) ->
    reset_nodes(State);
prepare_invocation(#agent_state{status = {error, _Reason}} = State) ->
    reset_nodes(State);
prepare_invocation(#agent_state{status = stopped}) ->
    {error, agent_stopped};
prepare_invocation(_State) ->
    ok.

-spec reset_nodes(#agent_state{}) -> ok | {error, term()}.
reset_nodes(State) ->
    case hayata_agent_sup:node_supervisor(
        State#agent_state.supervisor_pid
    ) of
        {ok, NodeSupPid} ->
            reset_nodes(
                NodeSupPid,
                State#agent_state.id,
                maps:keys(State#agent_state.nodes)
            );
        {error, Reason} ->
            {error, {node_supervisor_unavailable, Reason}}
    end.

-spec reset_nodes(pid(), term(), [atom()]) -> ok | {error, term()}.
reset_nodes(_NodeSupPid, _AgentId, []) ->
    ok;
reset_nodes(NodeSupPid, AgentId, [NodeId | Rest]) ->
    case hayata_node_sup:stop_node(NodeSupPid, NodeId) of
        ok ->
            start_reset_node(NodeSupPid, AgentId, NodeId, Rest);
        {error, not_found} ->
            start_reset_node(NodeSupPid, AgentId, NodeId, Rest);
        {error, Reason} ->
            {error, {node_reset_failed, NodeId, Reason}}
    end.

-spec start_reset_node(pid(), term(), atom(), [atom()]) ->
    ok | {error, term()}.
start_reset_node(NodeSupPid, AgentId, NodeId, Rest) ->
    case hayata_node_sup:start_node(
        NodeSupPid,
        NodeId,
        #{},
        [],
        AgentId
    ) of
        {ok, _Pid} ->
            reset_nodes(NodeSupPid, AgentId, Rest);
        {error, Reason} ->
            {error, {node_restart_failed, NodeId, Reason}}
    end.

-spec evaluate_policy(#agent_state{}) ->
    {ok, #agent_state{}} | {error, term(), #agent_state{}}.
evaluate_policy(State) ->
    Context = #{
        agent_id => State#agent_state.id,
        state => State#agent_state.state,
        input => State#agent_state.invocation_input,
        step => State#agent_state.current_step,
        max_steps => State#agent_state.max_steps,
        parallel_results => State#agent_state.parallel_results
    },
    try (State#agent_state.decision_policy)(Context) of
        {next, NodeId, Input} when is_atom(NodeId) ->
            start_next_node(NodeId, Input, State);
        {next, NodeIds, Input} when is_list(NodeIds) ->
            start_parallel_nodes(NodeIds, Input, State);

        {finish, Result} ->
            CancelledState = cancel_invocation_timeout(State),
            CompletedState = CancelledState#agent_state{
                status = completed,
                result = Result,
                last_error = undefined,
                active_execution = undefined
            },
            case persist_invocation_checkpoint(CompletedState) of
                ok ->
                    telemetry_stop(
                        CompletedState#agent_state.id,
                        CompletedState#agent_state.invocation_id,
                        CompletedState#agent_state.invocation_start_time
                    ),
                    {ok, notify_invocation_result(
                        CompletedState,
                        {ok, Result}
                    )};
                {error, Reason} ->
                    FailedState = fail_invocation_state(
                        Reason,
                        CompletedState
                    ),
                    case persist_invocation_checkpoint(FailedState) of
                        ok ->
                            telemetry_stop(
                                FailedState#agent_state.id,
                                FailedState#agent_state.invocation_id,
                                FailedState#agent_state.invocation_start_time
                            ),
                            {error, Reason, notify_invocation_result(
                                FailedState,
                                {error, Reason}
                            )};
                        {error, PersistReason} ->
                            {error, PersistReason, FailedState}
                    end
            end;
        {error, Reason} ->
            {error, Reason, fail_invocation(Reason, State)};
        Other ->
            Reason = {invalid_policy_decision, Other},
            {error, Reason, fail_invocation(Reason, State)}
    catch
        Class:Reason:Stacktrace ->
            Error = {policy_exception, Class, Reason, Stacktrace},
            FailedState = fail_invocation_exception(Class, Error, State),
            {error, Error, FailedState}
    end.

-spec start_next_node(term(), term(), #agent_state{}) ->
    {ok, #agent_state{}} | {error, term(), #agent_state{}}.
start_next_node(NodeId, Input, State) ->
    case maps:find(NodeId, State#agent_state.nodes) of
        error ->
            Reason = {unknown_node, NodeId},
            {error, Reason, fail_invocation(Reason, State)};
        {ok, _NodeFun} when State#agent_state.current_step >=
                            State#agent_state.max_steps ->
            Reason = max_steps_exceeded,
            {error, Reason, fail_invocation(Reason, State)};
        {ok, NodeFun} ->
            case hayata_node:whereis(State#agent_state.id, NodeId) of
                undefined ->
                    Reason = {node_not_running, NodeId},
                    {error, Reason, fail_invocation(Reason, State)};
                NodePid ->
                    start_node_execution(NodePid, NodeId, NodeFun, Input, State#agent_state{parallel_results = undefined})
            end
    end.

-spec start_node_execution(
    pid(),
    atom(),
    function(),
    term(),
    #agent_state{}
) -> {ok, #agent_state{}} | {error, term(), #agent_state{}}.
start_node_execution(NodePid, NodeId, NodeFun, Input, State) ->
    ExecutionId = make_ref(),
    NodeInput = maps:put(input, Input, State#agent_state.state),
    NodeContext = node_execution_context(
        NodeInput,
        NodeId,
        ExecutionId,
        State
    ),
    Task = fun(_Context) -> execute_node(NodeFun, NodeContext) end,
    PlannedState = State#agent_state{
        current_step = State#agent_state.current_step + 1,
        active_execution = #{
            node_id => NodeId,
            execution_id => ExecutionId,
            node_input => NodeInput
        }
    },
    case persist_invocation_checkpoint(PlannedState) of
        ok ->
            start_checkpointed_node_execution(
                NodePid,
                NodeId,
                ExecutionId,
                Task,
                PlannedState
            );
        {error, Reason} ->
            FailedState = fail_invocation(Reason, State),
            {error, Reason, FailedState}
    end.

-spec start_checkpointed_node_execution(
    pid(),
    atom(),
    reference(),
    function(),
    #agent_state{}
) -> {ok, #agent_state{}} | {error, term(), #agent_state{}}.
start_checkpointed_node_execution(NodePid, NodeId, ExecutionId, Task, PlannedState) ->
    case hayata_node:start_execution(
        NodePid,
        ExecutionId,
        [{node_result, Task}],
        30000,
        isolated,
        self()
    ) of
        {ok, ExecutionId} ->
            StartedState = emit_stream_event(
                PlannedState,
                node_started,
                #{
                    node_id => NodeId,
                    execution_id => ExecutionId
                }
            ),
            {ok, StartedState};
        {error, Reason} ->
            Error = {node_execution_start_failed, NodeId, Reason},
            FailedState = fail_invocation(Error, PlannedState),
            {error, Error, FailedState}
    end.

-spec execute_node(function(), map()) ->
    {ok, map() | {interrupt, map()}} | {error, term()}.
execute_node(NodeFun, NodeInput) ->
    try NodeFun(NodeInput) of
        UpdateMap when is_map(UpdateMap) ->
            {ok, UpdateMap};
        {interrupt, Request} when is_map(Request) ->
            {ok, {interrupt, Request}};
        Other ->
            {error, {invalid_node_result, Other}}
    catch
        Class:Reason:Stacktrace ->
            {error, {node_exception, Class, Reason, Stacktrace}}
    end.

-spec apply_node_result(map(), #agent_state{}) ->
    {ok, #agent_state{}} |
    {interrupt, map(), #agent_state{}} |
    {error, term(), #agent_state{}}.
apply_node_result(FinalResult, State) ->
    case {
        maps:get(status, FinalResult, undefined),
        maps:get(errors, FinalResult, #{}),
        maps:get(results, FinalResult, #{})
    } of
        {completed, Errors, _Results} when map_size(Errors) > 0 ->
            {error, {node_execution_failed, Errors}, State};
        {completed, _Errors, Results} ->
            case maps:find(node_result, Results) of
                {ok, {ok, {interrupt, Request}}} when is_map(Request) ->
                    ActiveExecution = State#agent_state.active_execution,
                    InterventionId = {
                        State#agent_state.invocation_id,
                        State#agent_state.current_step
                    },
                    Intervention = #{
                        intervention_id => InterventionId,
                        node_id => maps:get(node_id, ActiveExecution),
                        execution_id => maps:get(execution_id, ActiveExecution),
                        node_input => maps:get(node_input, ActiveExecution),
                        request => Request
                    },
                    PendingInterventions = maps:put(
                        InterventionId,
                        Intervention,
                        State#agent_state.pending_interventions
                    ),
                    {interrupt, Intervention, State#agent_state{
                        status = waiting_for_input,
                        active_execution = undefined,
                        pending_intervention = Intervention,
                        pending_interventions = PendingInterventions
                    }};
                {ok, {ok, Updates}} when is_map(Updates) ->
                    NewContext = maps:merge(State#agent_state.state, Updates),
                    {ok, State#agent_state{
                        state = NewContext,
                        active_execution = undefined
                    }};
                {ok, Other} ->
                    {error, {invalid_node_result, Other}, State};
                error ->
                    {error, missing_node_result, State}
            end;
        {Status, _Errors, _Results} ->
            {error, {node_execution_failed, Status}, State}
    end.

-spec extract_node_updates(map()) ->
    {ok, map()} | {interrupt, map()} | {error, term()}.
extract_node_updates(FinalResult) ->
    case {
        maps:get(status, FinalResult, undefined),
        maps:get(errors, FinalResult, #{}),
        maps:get(results, FinalResult, #{})
    } of
        {completed, Errors, _Results} when map_size(Errors) > 0 ->
            {error, {node_execution_failed, Errors}};
        {completed, _Errors, Results} ->
            case maps:find(node_result, Results) of
                {ok, {ok, {interrupt, Request}}} when is_map(Request) ->
                    {interrupt, Request};
                {ok, {ok, Updates}} when is_map(Updates) ->
                    {ok, Updates};
                {ok, Other} ->
                    {error, {invalid_node_result, Other}};
                error ->
                    {error, missing_node_result}
            end;
        {Status, _Errors, _Results} ->
            {error, {node_execution_failed, Status}}
    end.

-spec fail_invocation(term(), #agent_state{}) -> #agent_state{}.
fail_invocation(Reason, State) ->
    fail_invocation_terminal(Reason, State, failed).

-spec fail_invocation_exception(
    term(),
    term(),
    #agent_state{}
) -> #agent_state{}.
fail_invocation_exception(Class, Reason, State) ->
    FailedState = fail_invocation_state(Reason, State),
    case persist_invocation_checkpoint(FailedState) of
        ok ->
            notify_failed_invocation_exception(
                FailedState,
                Class,
                Reason
            );
        {error, PersistReason} ->
            notify_failed_invocation_exception(
                FailedState,
                Class,
                {terminal_checkpoint_save_failed, Reason, PersistReason}
            )
    end.

-spec notify_failed_invocation_exception(
    #agent_state{},
    term(),
    term()
) -> #agent_state{}.
notify_failed_invocation_exception(FailedState, Class, Reason) ->
    telemetry_exception(
        FailedState#agent_state.id,
        FailedState#agent_state.invocation_id,
        FailedState#agent_state.invocation_start_time,
        Class
    ),
    notify_invocation_result(FailedState, {error, Reason}).

-spec fail_invocation_terminal(
    term(),
    #agent_state{},
    failed
) -> #agent_state{}.
fail_invocation_terminal(Reason, State, failed) ->
    FailedState = fail_invocation_state(Reason, State),
    case persist_invocation_checkpoint(FailedState) of
        ok ->
            notify_failed_invocation(FailedState, Reason);
        {error, PersistReason} ->
            notify_failed_invocation(
                FailedState,
                {terminal_checkpoint_save_failed, Reason, PersistReason}
            )
    end.

-spec notify_failed_invocation(#agent_state{}, term()) ->
    #agent_state{}.
notify_failed_invocation(FailedState, Reason) ->
    telemetry:execute(
        [hayata, agent, invocation, stop],
        #{
            duration =>
                erlang:monotonic_time() -
                FailedState#agent_state.invocation_start_time
        },
        #{
            agent_id => FailedState#agent_state.id,
            invocation_id => FailedState#agent_state.invocation_id,
            status => failed
        }
    ),
    notify_invocation_result(FailedState, {error, Reason}).

-spec fail_invocation_state(term(), #agent_state{}) -> #agent_state{}.
fail_invocation_state(Reason, State) ->
    ExecutionCancelledState = cancel_active_execution(State),
    CancelledState = cancel_invocation_timeout(ExecutionCancelledState),
    CancelledState#agent_state{
        status = {error, Reason},
        result = undefined,
        last_error = Reason,
        active_execution = undefined
    }.

-spec default_decision_policy(map()) -> {finish, term()}.
default_decision_policy(Context) ->
    {finish, maps:get(state, Context)}.

-spec cancel_invocation_timeout(#agent_state{}) -> #agent_state{}.
cancel_invocation_timeout(#agent_state{timeout_ref = undefined} = State) ->
    State;
cancel_invocation_timeout(#agent_state{timeout_ref = TimeoutRef} = State) ->
    _ = erlang:cancel_timer(TimeoutRef),
    State#agent_state{timeout_ref = undefined}.

-spec cancel_active_execution(#agent_state{}) -> #agent_state{}.
cancel_active_execution(
    #agent_state{
        id = AgentId,
        active_execution = #{
            type := parallel,
            pending := Pending
        }
    } = State
) ->
    cancel_parallel_executions(
        AgentId,
        maps:to_list(Pending),
        State
    );
cancel_active_execution(
    #agent_state{
        id = AgentId,
        active_execution = #{
            node_id := NodeId,
            execution_id := ExecutionId
        }
    } = State
) ->
    case hayata_node:whereis(AgentId, NodeId) of
        undefined ->
            State;
        NodePid ->
            case hayata_node:cancel_execution(NodePid, ExecutionId) of
                ok ->
                    State;
                {error, _Reason} ->
                    State
            end
    end;
cancel_active_execution(State) ->
    State.

-spec cancel_parallel_executions(
    term(),
    [{atom(), reference()}],
    #agent_state{}
) -> #agent_state{}.
cancel_parallel_executions(_AgentId, [], State) ->
    State;
cancel_parallel_executions(AgentId, [{NodeId, ExecutionId} | Rest], State) ->
    case hayata_node:whereis(AgentId, NodeId) of
        undefined ->
            cancel_parallel_executions(AgentId, Rest, State);
        NodePid ->
            _ = hayata_node:cancel_execution(NodePid, ExecutionId),
            cancel_parallel_executions(AgentId, Rest, State)
    end.

-spec notify_invocation_result(#agent_state{}, term()) ->
    #agent_state{}.
notify_invocation_result(#agent_state{invocation_id = InvocationId, subscription_pid = SubscriptionPid} = State, Outcome) when is_pid(SubscriptionPid) ->
    StreamState = emit_terminal_stream_event(State, Outcome),
    SubscriptionPid ! {hayata_agent_result, InvocationId, Outcome},
    StreamState#agent_state{subscription_pid = undefined};
notify_invocation_result(State, _Outcome) ->
    State.


-spec telemetry_start(term(), reference()) -> ok.
telemetry_start(AgentId, InvocationId) ->
    telemetry:execute(
        [hayata, agent, invocation, start],
        #{system_time => erlang:system_time()},
        #{
            agent_id => AgentId,
            invocation_id => InvocationId
        }
    ).

-spec telemetry_stop(term(), reference(), integer()) -> ok.
telemetry_stop(AgentId, InvocationId, StartTime) ->
    telemetry:execute(
        [hayata, agent, invocation, stop],
        #{
            duration => erlang:monotonic_time() - StartTime
        },
        #{
            agent_id => AgentId,
            invocation_id => InvocationId,
            status => completed
        }
    ).

-spec telemetry_exception(
    term(),
    reference(),
    integer(),
    term()
) -> ok.
telemetry_exception(AgentId, InvocationId, StartTime, Class) ->
    telemetry:execute(
        [hayata, agent, invocation, exception],
        #{
            duration => erlang:monotonic_time() - StartTime
        },
        #{
            agent_id => AgentId,
            invocation_id => InvocationId,
            class => Class
        }
    ).

-spec start_parallel_nodes([atom()], term(), #agent_state{}) ->
    {ok, #agent_state{}} | {error, term(), #agent_state{}}.
start_parallel_nodes([], _Input, State) ->
    Reason = {invalid_parallel_nodes, empty_list},
    {error, Reason, fail_invocation(Reason, State)};
start_parallel_nodes(NodeIds, Input, State) ->
    case validate_parallel_nodes(NodeIds, State) of
        ok ->
            RemainingSteps =
                State#agent_state.max_steps -
                State#agent_state.current_step,
            case length(NodeIds) =< RemainingSteps of
                true ->
                    start_parallel_node_executions(
                        NodeIds,
                        Input,
                        State#agent_state{parallel_results = undefined}
                    );
                false ->
                    Reason = max_steps_exceeded,
                    {error, Reason, fail_invocation(Reason, State)}
            end;
        {error, Reason} ->
            {error, Reason, fail_invocation(Reason, State)}
    end.

-spec validate_parallel_nodes([atom()], #agent_state{}) ->
    ok | {error, term()}.
validate_parallel_nodes(NodeIds, State) ->
    case length(NodeIds) =:= length(lists:usort(NodeIds)) of
        false ->
            {error, {invalid_parallel_nodes, duplicate_node_ids}};
        true ->
            validate_parallel_node_ids(NodeIds, State)
    end.

-spec validate_parallel_node_ids([atom()], #agent_state{}) ->
    ok | {error, term()}.
validate_parallel_node_ids([], _State) ->
    ok;
validate_parallel_node_ids([NodeId | Rest], State) ->
    case maps:find(NodeId, State#agent_state.nodes) of
        error ->
            {error, {unknown_node, NodeId}};
        {ok, _NodeFun} ->
            case hayata_node:whereis(State#agent_state.id, NodeId) of
                undefined ->
                    {error, {node_not_running, NodeId}};
                _NodePid ->
                    validate_parallel_node_ids(Rest, State)
            end
    end.

start_parallel_node_executions(NodeIds, Input, State) ->
    NodeInput = maps:put(input, Input, State#agent_state.state),
    Transition = #{
        type => parallel,
        node_ids => NodeIds,
        node_input => NodeInput,
        pending => #{},
        results => #{}
    },
    start_parallel_node_executions(
        NodeIds,
        Input,
        Transition,
        State
    ).

-spec start_parallel_node_executions(
    [atom()],
    term(),
    map(),
    #agent_state{}
) -> {ok, #agent_state{}} | {error, term(), #agent_state{}}.
start_parallel_node_executions([], _Input, Transition, State) ->
    UpdatedState = State#agent_state{
        active_execution = Transition
    },
    case persist_invocation_checkpoint(UpdatedState) of
        ok ->
            {ok, UpdatedState};
        {error, Reason} ->
            FailedState = fail_invocation(Reason, UpdatedState),
            {error, Reason, FailedState}
    end;
start_parallel_node_executions([NodeId | Rest], Input, Transition, State) ->
    NodeFun = maps:get(NodeId, State#agent_state.nodes),
    NodePid = hayata_node:whereis(State#agent_state.id, NodeId),
    ExecutionId = make_ref(),
    NodeInput = maps:get(node_input, Transition),
    NodeContext = node_execution_context(
        NodeInput,
        NodeId,
        ExecutionId,
        State
    ),
    Task = fun(_Context) -> execute_node(NodeFun, NodeContext) end,
    StartExecution = State#agent_state.execution_starter,

    Pending = maps:put(
        NodeId,
        ExecutionId,
        maps:get(pending, Transition)
    ),
    UpdatedTransition = Transition#{pending => Pending},
    PlannedState = State#agent_state{
        current_step = State#agent_state.current_step + 1,
        active_execution = UpdatedTransition
    },

    case persist_invocation_checkpoint(PlannedState) of
        ok ->
            case StartExecution(
                NodePid,
                ExecutionId,
                [{node_result, Task}],
                30000,
                parallel,
                self()
            ) of
                {ok, ExecutionId} ->
                    StartedState = emit_stream_event(
                        PlannedState,
                        node_started,
                        #{
                            node_id => NodeId,
                            execution_id => ExecutionId
                        }
                    ),
                    start_parallel_node_executions(
                        Rest,
                        Input,
                        UpdatedTransition,
                        StartedState
                    );
                {error, Reason} ->
                    Error = {node_execution_start_failed, NodeId, Reason},
                    FailedState = fail_invocation(Error, PlannedState),
                    {error, Error, FailedState}
            end;
        {error, Reason} ->
            FailedState = fail_invocation(Reason, PlannedState),
            {error, Reason, FailedState}
    end.

-spec create_invocation_checkpoint(#agent_state{}) ->
    ok | {error, term()}.
create_invocation_checkpoint(State) ->
    Checkpoint = #{
        invocation_id => State#agent_state.invocation_id,
        input => State#agent_state.invocation_input,
        state => State#agent_state.state,
        current_step => State#agent_state.current_step,
        active_execution => State#agent_state.active_execution,
        parallel_results => State#agent_state.parallel_results,
        result => State#agent_state.result,
        last_error => State#agent_state.last_error,
        status => running,
        pending_interventions => State#agent_state.pending_interventions
    },
    case hayata_task_store:create_invocation(
        State#agent_state.id,
        Checkpoint
    ) of
        {ok, created} ->
            ok;
        {ok, existing} ->
            {error, invocation_already_exists};
        {error, Reason} ->
            {error, {invocation_checkpoint_create_failed, Reason}}
    end.

-spec start_persisted_invocation(#agent_state{}) ->
    {reply, term(), #agent_state{}}.
start_persisted_invocation(State) ->
    InvocationId = State#agent_state.invocation_id,
    TimeoutRef = erlang:send_after(
        State#agent_state.execution_timeout,
        self(),
        {invocation_timeout, InvocationId}
    ),
    TimedState = State#agent_state{
        timeout_ref = TimeoutRef
    },
    case persist_invocation_checkpoint(TimedState) of
        ok ->
            telemetry_start(
                TimedState#agent_state.id,
                InvocationId
            ),
            StartedState = emit_stream_event(
                TimedState,
                invocation_started,
                #{}
            ),
            evaluate_persisted_invocation(StartedState);
        {error, Reason} ->
            _ = erlang:cancel_timer(TimeoutRef),
            {reply, {error, Reason}, State}
    end.

-spec evaluate_persisted_invocation(#agent_state{}) ->
    {reply, term(), #agent_state{}}.
evaluate_persisted_invocation(State) ->
    case evaluate_policy(State) of
        {ok, UpdatedState} ->
            case persist_invocation_checkpoint(UpdatedState) of
                ok ->
                    {reply, {ok, UpdatedState#agent_state.invocation_id},
                     UpdatedState};
                {error, Reason} ->
                    {reply, {error, Reason}, UpdatedState}
            end;
        {error, Reason, UpdatedState} ->
            case persist_invocation_checkpoint(UpdatedState) of
                ok ->
                    {reply, {error, Reason}, UpdatedState};
                {error, PersistReason} ->
                    {reply, {error, PersistReason}, UpdatedState}
            end
    end.

-spec persist_invocation_checkpoint(#agent_state{}) ->
    ok | {error, term()}.
persist_invocation_checkpoint(State) ->
    Checkpoint = #{
        agent_id => State#agent_state.id,
        invocation_id => State#agent_state.invocation_id,
        input => State#agent_state.invocation_input,
        state => State#agent_state.state,
        current_step => State#agent_state.current_step,
        active_execution => State#agent_state.active_execution,
        parallel_results => State#agent_state.parallel_results,
        result => State#agent_state.result,
        last_error => State#agent_state.last_error,
        status => checkpoint_status(State#agent_state.status),
        execution_status => State#agent_state.status,
        pending_intervention => State#agent_state.pending_intervention,
        pending_interventions => State#agent_state.pending_interventions
    },
    case hayata_task_store:save_invocation(Checkpoint) of
        ok ->
            ok;
        {error, Reason} ->
            {error, {invocation_checkpoint_save_failed, Reason}}
    end.

-spec checkpoint_status(term()) -> running | completed | failed.
checkpoint_status(waiting_for_input) ->
    running;
checkpoint_status(running) ->
    running;
checkpoint_status(recovery_required) ->
    running;
checkpoint_status(completed) ->
    completed;
checkpoint_status({error, _Reason}) ->
    failed;
checkpoint_status(_Status) ->
    failed.

-spec legacy_pending_interventions(map()) -> map().
legacy_pending_interventions(Checkpoint) ->
    case maps:get(pending_intervention, Checkpoint, undefined) of
        undefined -> #{};
        Intervention ->
            case maps:find(intervention_id, Intervention) of
                {ok, InterventionId} -> #{InterventionId => Intervention};
                error -> #{}
            end
    end.

-spec resume_intervention(term(), term(), #agent_state{}) ->
    {reply, term(), #agent_state{}}.
resume_intervention(InterventionId, Response,
    #agent_state{status = Status, pending_interventions = Pending} = State)
        when Status =:= waiting_for_input; Status =:= running ->
    case maps:find(InterventionId, Pending) of
        error ->
            {reply, {error, intervention_not_found}, State};
        {ok, Intervention} ->
            case intervention_belongs_to_invocation(
                InterventionId,
                State#agent_state.invocation_id
            ) of
                true ->
                    resume_pending_intervention(
                        InterventionId,
                        Intervention,
                        Response,
                        State
                    );
                false ->
                    {reply, {error, intervention_not_found}, State}
            end
    end;
resume_intervention(_InterventionId, _Response,
    #agent_state{status = Status} = State) ->
    case Status of
        waiting_for_input -> {reply, {error, no_pending_intervention}, State};
        _ -> {reply, {error, no_pending_intervention}, State}
    end.

-spec intervention_belongs_to_invocation(term(), term()) -> boolean().
intervention_belongs_to_invocation({InvocationId, _Step}, InvocationId) ->
    true;
intervention_belongs_to_invocation({InvocationId, _Step, _NodeId}, InvocationId) ->
    true;
intervention_belongs_to_invocation(_InterventionId, _InvocationId) ->
    false.

-spec resume_pending_intervention(term(), map(), term(), #agent_state{}) ->
    {reply, term(), #agent_state{}}.
resume_pending_intervention(InterventionId, Intervention, Response, State) ->
    NodeId = maps:get(node_id, Intervention),
    ExecutionId = make_ref(),
    NodeInput = maps:put(
        hayata_intervention,
        #{
            intervention_id => InterventionId,
            node_id => NodeId,
            request => maps:get(request, Intervention),
            response => Response
        },
        maps:get(node_input, Intervention)
    ),
    RemainingInterventions = maps:remove(
        InterventionId,
        State#agent_state.pending_interventions
    ),
    LegacyIntervention = first_pending_intervention(RemainingInterventions),
    case State#agent_state.active_execution of
        #{type := parallel} = Transition ->
            resume_parallel_intervention(
                NodeId,
                ExecutionId,
                NodeInput,
                Transition,
                RemainingInterventions,
                LegacyIntervention,
                State
            );
        _ ->
            resume_sequential_intervention(
                NodeId,
                ExecutionId,
                NodeInput,
                RemainingInterventions,
                LegacyIntervention,
                State
            )
    end.

-spec first_pending_intervention(map()) -> map() | undefined.
first_pending_intervention(Pending) ->
    case maps:values(Pending) of
        [Intervention | _] -> Intervention;
        [] -> undefined
    end.

-spec resume_sequential_intervention(
    atom(), reference(), map(), map(), map() | undefined, #agent_state{}
) -> {reply, term(), #agent_state{}}.
resume_sequential_intervention(
    NodeId, ExecutionId, NodeInput, Pending, Legacy, State
) ->
    case {
        maps:find(NodeId, State#agent_state.nodes),
        hayata_node:whereis(State#agent_state.id, NodeId)
    } of
        {{ok, NodeFun}, NodePid} when is_pid(NodePid) ->
            Context = node_execution_context(
                NodeInput, NodeId, ExecutionId, State
            ),
            Task = fun(_Context) -> execute_node(NodeFun, Context) end,
            PlannedState = State#agent_state{
                status = running,
                active_execution = #{
                    node_id => NodeId,
                    execution_id => ExecutionId,
                    node_input => NodeInput
                },
                pending_interventions = Pending,
                pending_intervention = Legacy,
                timeout_ref = undefined
            },
            resume_checkpointed_node(
                NodePid, NodeId, ExecutionId, Task, PlannedState, State
            );
        {error, _} ->
            {reply, {error, {unknown_node, NodeId}}, State};
        {{ok, _}, undefined} ->
            {reply, {error, {node_not_running, NodeId}}, State}
    end.

-spec resume_checkpointed_node(
    pid(), atom(), reference(), function(), #agent_state{}, #agent_state{}
) -> {reply, term(), #agent_state{}}.
resume_checkpointed_node(NodePid, NodeId, ExecutionId, Task, Planned, Original) ->
    case persist_invocation_checkpoint(Planned) of
        ok ->
            case hayata_node:start_execution(
                NodePid, ExecutionId, [{node_result, Task}],
                Planned#agent_state.execution_timeout, isolated, self()
            ) of
                {ok, ExecutionId} ->
                    Timed = arm_invocation_timeout(Planned),
                    Resolved = notify_intervention_resolved(
                        Timed,
                        maps:get(hayata_intervention, maps:get(node_input,
                            Planned#agent_state.active_execution))
                    ),
                    Started = emit_stream_event(Resolved, node_started, #{
                        node_id => NodeId, execution_id => ExecutionId
                    }),
                    _ = persist_invocation_checkpoint(Started),
                    {reply, {ok, ExecutionId}, Started};
                {error, Reason} ->
                    rollback_resume_checkpoint(
                        {node_execution_start_failed, NodeId, Reason},
                        Original
                    )
            end;
        {error, Reason} ->
            {reply, {error, Reason}, Original}
    end.

-spec resume_parallel_intervention(
    atom(), reference(), map(), map(), map(), map() | undefined, #agent_state{}
) -> {reply, term(), #agent_state{}}.
resume_parallel_intervention(
    NodeId, ExecutionId, NodeInput, Transition, PendingInterventions, Legacy, State
) ->
    case {
        maps:find(NodeId, State#agent_state.nodes),
        hayata_node:whereis(State#agent_state.id, NodeId)
    } of
        {{ok, NodeFun}, NodePid} when is_pid(NodePid) ->
            Suspended = maps:remove(NodeId, maps:get(suspended, Transition, #{})),
            Pending = maps:put(NodeId, ExecutionId, maps:get(pending, Transition)),
            NodeInputs = maps:put(
                NodeId,
                NodeInput,
                maps:get(node_inputs, Transition, #{})
            ),
            UpdatedTransition = Transition#{
                pending => Pending,
                suspended => Suspended,
                node_inputs => NodeInputs
            },
            Context = node_execution_context(NodeInput, NodeId, ExecutionId, State),
            Task = fun(_Context) -> execute_node(NodeFun, Context) end,
            Planned = State#agent_state{
                status = running,
                active_execution = UpdatedTransition,
                pending_interventions = PendingInterventions,
                pending_intervention = Legacy
            },
            case persist_invocation_checkpoint(Planned) of
                ok ->
                    StartExecution = Planned#agent_state.execution_starter,
                    case StartExecution(
                        NodePid, ExecutionId, [{node_result, Task}],
                        Planned#agent_state.execution_timeout, parallel, self()
                    ) of
                        {ok, ExecutionId} ->
                            Timed = arm_invocation_timeout(Planned),
                            Resolved = notify_intervention_resolved(
                                Timed,
                                maps:get(hayata_intervention, NodeInput)
                            ),
                            Started = emit_stream_event(Resolved, node_started, #{
                                node_id => NodeId, execution_id => ExecutionId
                            }),
                            _ = persist_invocation_checkpoint(Started),
                            {reply, {ok, ExecutionId}, Started};
                        {error, Reason} ->
                            rollback_resume_checkpoint(
                                {node_execution_start_failed, NodeId, Reason},
                                State
                            )
                    end;
                {error, Reason} ->
                    {reply, {error, Reason}, State}
            end;
        {error, _} ->
            {reply, {error, {unknown_node, NodeId}}, State};
        {{ok, _}, undefined} ->
            {reply, {error, {node_not_running, NodeId}}, State}
    end.

-spec notify_intervention_resolved(#agent_state{}, map()) -> #agent_state{}.
notify_intervention_resolved(State, Intervention) ->
    InterventionId = maps:get(intervention_id, Intervention),
    NodeId = maps:get(node_id, State#agent_state.active_execution,
        maps:get(node_id, Intervention, undefined)),
    telemetry:execute(
        [hayata, agent, human_intervention, resolved],
        #{},
        #{
            agent_id => State#agent_state.id,
            invocation_id => State#agent_state.invocation_id,
            intervention_id => InterventionId,
            node_id => NodeId
        }
    ),
    emit_stream_event(
        State,
        human_intervention_resolved,
        Intervention#{node_id => NodeId}
    ).

-spec arm_invocation_timeout(#agent_state{}) -> #agent_state{}.
arm_invocation_timeout(#agent_state{timeout_ref = TimeoutRef} = State)
        when is_reference(TimeoutRef) ->
    State;
arm_invocation_timeout(State) ->
    TimeoutRef = erlang:send_after(
        State#agent_state.execution_timeout,
        self(),
        {invocation_timeout, State#agent_state.invocation_id}
    ),
    State#agent_state{timeout_ref = TimeoutRef}.

-spec rollback_resume_checkpoint(term(), #agent_state{}) ->
    {reply, term(), #agent_state{}}.
rollback_resume_checkpoint(Reason, OriginalState) ->
    case persist_invocation_checkpoint(OriginalState) of
        ok -> {reply, {error, Reason}, OriginalState};
        {error, PersistReason} ->
            {reply, {error, {resume_failed_checkpoint_rollback_failed,
                Reason, PersistReason}}, OriginalState}
    end.

-spec persist_parallel_result(
    map(),
    map(),
    map(),
    map(),
    #agent_state{}
) -> {noreply, #agent_state{}}.
persist_parallel_result(
    UpdatedTransition,
    Remaining,
    Results,
    Transition,
    State
) ->
    Suspended = maps:get(suspended, UpdatedTransition, #{}),
    case {
        map_size(Remaining),
        map_size(Suspended),
        map_size(State#agent_state.pending_interventions)
    } of
        {0, 0, 0} ->
            OrderedResults = [
                maps:get(ResultNodeId, Results)
             || ResultNodeId <- maps:get(node_ids, Transition)
            ],
            UpdatedState = State#agent_state{
                active_execution = undefined,
                parallel_results = OrderedResults
            },
            case persist_invocation_checkpoint(UpdatedState) of
                ok ->
                    case evaluate_policy(UpdatedState) of
                        {ok, NextState} ->
                            {noreply, NextState};
                        {error, _Reason, NextState} ->
                            _ = persist_invocation_checkpoint(NextState),
                            {noreply, NextState}
                    end;
                {error, Reason} ->
                    FailedState = fail_invocation(
                        Reason,
                        UpdatedState
                    ),
                    _ = persist_invocation_checkpoint(FailedState),
                    {noreply, FailedState}
            end;
        _ ->
            NextStatus = case {
                map_size(Suspended),
                map_size(State#agent_state.pending_interventions)
            } of
                {SuspendedCount, _} when SuspendedCount > 0 ->
                    waiting_for_input;
                {0, PendingCount} when PendingCount > 0 ->
                    waiting_for_input;
                _ ->
                    running
            end,
            UpdatedState0 = State#agent_state{
                status = NextStatus,
                active_execution = UpdatedTransition
            },
            UpdatedState = case map_size(Remaining) of
                0 ->
                    cancel_invocation_timeout(UpdatedState0);
                _ ->
                    UpdatedState0
            end,
            case persist_invocation_checkpoint(UpdatedState) of
                ok ->
                    {noreply, UpdatedState};
                {error, Reason} ->
                    FailedState = fail_invocation(
                        Reason,
                        UpdatedState
                    ),
                    _ = persist_invocation_checkpoint(FailedState),
                    {noreply, FailedState}
            end
    end.

-spec restore_invocation_state(#agent_state{}) -> #agent_state{}.
restore_invocation_state(State) ->
    case hayata_task_store:get_active_invocation(
        State#agent_state.id
    ) of
        {ok, Checkpoint} ->
            State#agent_state{
                status = restored_invocation_status(Checkpoint),
                pending_intervention = maps:get(
                    pending_intervention,
                    Checkpoint,
                    undefined
                ),
                pending_interventions = maps:get(
                    pending_interventions,
                    Checkpoint,
                    legacy_pending_interventions(Checkpoint)
                ),
                state = maps:get(
                    state,
                    Checkpoint,
                    State#agent_state.initial_state
                ),
                current_step = maps:get(
                    current_step,
                    Checkpoint,
                    0
                ),
                invocation_id = maps:get(
                    invocation_id,
                    Checkpoint
                ),
                invocation_input = maps:get(input, Checkpoint, undefined),
                active_execution = maps:get(
                    active_execution,
                    Checkpoint,
                    undefined
                ),
                parallel_results = maps:get(
                    parallel_results,
                    Checkpoint,
                    undefined
                ),
                result = maps:get(result, Checkpoint, undefined),
                last_error = maps:get(last_error, Checkpoint, undefined)
            };
        {error, not_found} ->
            State;
        {error, _Reason} ->
            State
    end.

-spec restored_invocation_status(map()) ->
    waiting_for_input | recovery_required.
restored_invocation_status(Checkpoint) ->
    case {
        maps:get(execution_status, Checkpoint, recovery_required),
        maps:get(active_execution, Checkpoint, undefined)
    } of
        {
            waiting_for_input,
            #{type := parallel, pending := Pending}
        } when is_map(Pending), map_size(Pending) > 0 ->
            recovery_required;
        {waiting_for_input, _ActiveExecution} ->
            waiting_for_input;
        _ ->
            recovery_required
    end.

-spec inspect_recovery_tasks(#agent_state{}) -> map().
inspect_recovery_tasks(
    #agent_state{
        status = recovery_required,
        id = AgentId,
        active_execution = #{
            node_id := NodeId,
            execution_id := ExecutionId
        }
    }
) ->
    #{
        NodeId => inspect_recovery_task(
            AgentId,
            NodeId,
            ExecutionId
        )
    };
inspect_recovery_tasks(
    #agent_state{
        status = recovery_required,
        id = AgentId,
        active_execution = #{
            type := parallel,
            pending := Pending
        }
    }
) ->
    maps:map(
        fun(NodeId, ExecutionId) ->
            inspect_recovery_task(
                AgentId,
                NodeId,
                ExecutionId
            )
        end,
        Pending
    );
inspect_recovery_tasks(_State) ->
    #{}.

-spec inspect_recovery_task(term(), atom(), reference()) -> term().
inspect_recovery_task(AgentId, NodeId, ExecutionId) ->
    case hayata_task_store:inspect_task(
        {AgentId, NodeId, ExecutionId, node_result}
    ) of
        {ok, not_started} ->
            not_started;
        {ok, {completed, Result}} ->
            {completed, Result};
        {error, task_execution_uncertain} ->
            task_execution_uncertain;
        {error, Reason} ->
            {inspection_error, Reason}
    end.

-spec recover_node_execution(
    atom(),
    reference(),
    map(),
    #agent_state{}
) -> {reply, term(), #agent_state{}}.
recover_node_execution(NodeId, ExecutionId, NodeInput, State) ->
    TaskKey = {
        State#agent_state.id,
        NodeId,
        ExecutionId,
        node_result
    },
    case hayata_task_store:inspect_task(TaskKey) of
        {error, task_execution_uncertain} ->
            {reply, {error, task_execution_uncertain}, State};
        {error, Reason} ->
            {reply, {error, {task_inspection_failed, Reason}}, State};
        {ok, TaskStatus} ->
            recover_inspected_node_execution(
                NodeId,
                ExecutionId,
                NodeInput,
                TaskStatus,
                State
            )
    end.

-spec recover_inspected_node_execution(
    atom(),
    reference(),
    map(),
    not_started | {completed, term()},
    #agent_state{}
) -> {reply, term(), #agent_state{}}.
recover_inspected_node_execution(NodeId, ExecutionId, NodeInput, _TaskStatus, State) ->
    case {
        maps:find(NodeId, State#agent_state.nodes),
        hayata_node:whereis(State#agent_state.id, NodeId)
    } of
        {{ok, NodeFun}, NodePid} when is_pid(NodePid) ->
            RecoveredState = State#agent_state{
                status = running,
                invocation_start_time = erlang:monotonic_time(),
                timeout_ref = undefined
            },
            case persist_invocation_checkpoint(RecoveredState) of
                ok ->
                    recover_persisted_node_execution(
                        NodePid,
                        NodeFun,
                        NodeInput,
                        ExecutionId,
                        RecoveredState,
                        State
                    );
                {error, Reason} ->
                    {reply, {error, {checkpoint_save_failed, Reason}}, State}
            end;
        {error, _NodePid} ->
            {reply, {error, {unknown_node, NodeId}}, State};
        {{ok, _NodeFun}, undefined} ->
            {reply, {error, {node_not_running, NodeId}}, State}
    end.

-spec recover_persisted_node_execution(
    pid(),
    function(),
    map(),
    reference(),
    #agent_state{},
    #agent_state{}
) -> {reply, term(), #agent_state{}}.
recover_persisted_node_execution(NodePid, NodeFun, NodeInput, ExecutionId, RecoveredState, OriginalState) ->
    Task = fun(_Context) -> execute_node(NodeFun, NodeInput) end,
    case hayata_node:recover_execution(
        NodePid,
        ExecutionId,
        [{node_result, Task}],
        RecoveredState#agent_state.execution_timeout,
        isolated,
        self()
    ) of
        {ok, ExecutionId} ->
            {reply, {ok, ExecutionId}, RecoveredState};
        {error, Reason} ->
            rollback_recovery_checkpoint(Reason, OriginalState)
    end.

-spec rollback_recovery_checkpoint(
    term(),
    #agent_state{}
) -> {reply, term(), #agent_state{}}.
rollback_recovery_checkpoint(Reason, OriginalState) ->
    case persist_invocation_checkpoint(OriginalState) of
        ok ->
            {reply, {error, Reason}, OriginalState};
        {error, PersistReason} ->
            Error = {
                recovery_failed_checkpoint_rollback_failed,
                Reason,
                PersistReason
            },
            {reply, {error, Error}, OriginalState}
    end.

-spec recover_parallel_execution(map(), #agent_state{}) ->
    {reply, term(), #agent_state{}}.
recover_parallel_execution(Transition, State) ->
    Pending = maps:get(pending, Transition),
    AgentId = State#agent_state.id,
    Inspections = maps:map(
        fun(NodeId, ExecutionId) ->
            inspect_recovery_task(AgentId, NodeId, ExecutionId)
        end,
        Pending
    ),
    case validate_parallel_recovery(Inspections) of
        ok ->
            recover_inspected_parallel_execution(
                Transition,
                Inspections,
                State
            );
        {error, Reason} ->
            {reply, {error, Reason}, State}
    end.

-spec validate_parallel_recovery(map()) ->
    ok | {error, term()}.
validate_parallel_recovery(Inspections) ->
    case lists:member(
        task_execution_uncertain,
        maps:values(Inspections)
    ) of
        true ->
            {error, task_execution_uncertain};
        false ->
            case [
                Reason
             || {inspection_error, Reason} <-
                    maps:values(Inspections)
            ] of
                [Reason | _] ->
                    {error, {task_inspection_failed, Reason}};
                [] ->
                    ok
            end
    end.

-spec recover_inspected_parallel_execution(
    map(),
    map(),
    #agent_state{}
) -> {reply, term(), #agent_state{}}.
recover_inspected_parallel_execution(Transition, Inspections, State) ->
    Pending = maps:get(pending, Transition),
    Results = maps:get(results, Transition),
    case merge_completed_parallel_tasks(
        maps:to_list(Inspections),
        Pending,
        Results
    ) of
        {ok, Remaining, UpdatedResults} ->
            UpdatedTransition = Transition#{
                pending => Remaining,
                results => UpdatedResults
            },
            recover_parallel_remaining(
                UpdatedTransition,
                State
            );
        {error, Reason} ->
            {reply, {error, Reason}, State}
    end.

-spec merge_completed_parallel_tasks(
    [{atom(), term()}],
    map(),
    map()
) -> {ok, map(), map()} | {error, term()}.
merge_completed_parallel_tasks([], Pending, Results) ->
    {ok, Pending, Results};
merge_completed_parallel_tasks([{NodeId, {completed, {ok, Updates}}} | Rest], Pending, Results) when is_map(Updates) ->
    merge_completed_parallel_tasks(
        Rest,
        maps:remove(NodeId, Pending),
        maps:put(NodeId, Updates, Results)
    );
merge_completed_parallel_tasks([{NodeId, {completed, Other}} | _Rest], _Pending, _Results) ->
    {error, {invalid_recovered_node_result, NodeId, Other}};
merge_completed_parallel_tasks([{_NodeId, not_started} | Rest], Pending, Results) ->
    merge_completed_parallel_tasks(Rest, Pending, Results).


-spec recover_parallel_remaining(map(), #agent_state{}) ->
    {reply, term(), #agent_state{}}.
recover_parallel_remaining(Transition, State) ->
    Pending = maps:get(pending, Transition),
    case {map_size(Pending), map_size(maps:get(suspended, Transition, #{}))} of
        {0, SuspendedCount} when SuspendedCount > 0 ->
            WaitingState = State#agent_state{
                status = waiting_for_input,
                active_execution = Transition,
                invocation_start_time = erlang:monotonic_time(),
                timeout_ref = undefined
            },
            case persist_invocation_checkpoint(WaitingState) of
                ok -> {reply, {ok, waiting_for_input}, WaitingState};
                {error, Reason} -> {reply, {error, Reason}, State}
            end;
        {0, 0} ->
            continue_recovered_parallel_execution(Transition, State);
        _ ->
            case maps:find(node_input, Transition) of
                {ok, NodeInput} when is_map(NodeInput) ->
                    case validate_parallel_recovery_nodes(
                        maps:to_list(Pending),
                        State
                    ) of
                        ok ->
                            prepare_parallel_recovery(
                                Transition,
                                NodeInput,
                                State
                            );
                        {error, Reason} ->
                            {reply, {error, Reason}, State}
                    end;
                _ ->
                    {reply, {error, missing_parallel_node_input}, State}
            end
    end.

-spec validate_parallel_recovery_nodes(
    [{atom(), reference()}],
    #agent_state{}
) -> ok | {error, term()}.
validate_parallel_recovery_nodes([], _State) ->
    ok;
validate_parallel_recovery_nodes([{NodeId, _ExecutionId} | Rest], State) ->
    case maps:find(NodeId, State#agent_state.nodes) of
        error ->
            {error, {unknown_node, NodeId}};
        {ok, _NodeFun} ->
            case hayata_node:whereis(State#agent_state.id, NodeId) of
                undefined ->
                    {error, {node_not_running, NodeId}};
                _NodePid ->
                    validate_parallel_recovery_nodes(Rest, State)
            end
    end.

-spec prepare_parallel_recovery(
    map(),
    map(),
    #agent_state{}
) -> {reply, term(), #agent_state{}}.
prepare_parallel_recovery(Transition, NodeInput, OriginalState) ->
    RecoveredState = OriginalState#agent_state{
        status = running,
        active_execution = Transition,
        invocation_start_time = erlang:monotonic_time(),
        timeout_ref = undefined
    },
    case persist_invocation_checkpoint(RecoveredState) of
        ok ->
            recover_parallel_pending_nodes(
                ordered_pending_tasks(Transition),
                NodeInput,
                RecoveredState,
                OriginalState,
                [],
                undefined
            );
        {error, Reason} ->
            {reply, {error, Reason}, OriginalState}
    end.

-spec recover_parallel_pending_nodes(
    [{atom(), reference()}],
    map(),
    #agent_state{},
    #agent_state{},
    [{atom(), reference()}],
    reference() | undefined
) -> {reply, term(), #agent_state{}}.
recover_parallel_pending_nodes(
    [],
    _NodeInput,
    RecoveredState,
    _OriginalState,
    _Started,
    FirstExecutionId
) ->
    {reply, {ok, FirstExecutionId}, RecoveredState};
recover_parallel_pending_nodes(
    [{NodeId, ExecutionId} | Rest],
    NodeInput,
    RecoveredState,
    OriginalState,
    Started,
    FirstExecutionId
) ->
    NodeFun = maps:get(NodeId, RecoveredState#agent_state.nodes),
    NodePid = hayata_node:whereis(
        RecoveredState#agent_state.id,
        NodeId
    ),
    BranchNodeInput = maps:get(
        NodeId,
        maps:get(node_inputs, RecoveredState#agent_state.active_execution, #{}),
        NodeInput
    ),
    Task = fun(_Context) -> execute_node(NodeFun, BranchNodeInput) end,
    RecoveryResult = try
        hayata_node:recover_execution(
            NodePid,
            ExecutionId,
            [{node_result, Task}],
            RecoveredState#agent_state.execution_timeout,
            parallel,
            self()
        )
    catch
        exit:Reason ->
            {error, {node_call_exit, Reason}}
    end,
    case RecoveryResult of
        {ok, ExecutionId} ->
            NextFirstExecutionId = case FirstExecutionId of
                undefined -> ExecutionId;
                _ -> FirstExecutionId
            end,
            recover_parallel_pending_nodes(
                Rest,
                NodeInput,
                RecoveredState,
                OriginalState,
                [{NodeId, ExecutionId} | Started],
                NextFirstExecutionId
            );
        {error, ReasonResult} ->
            cancel_recovered_parallel_nodes(Started, OriginalState),
            rollback_recovery_checkpoint(
                {parallel_node_recovery_failed, NodeId, ReasonResult},
                OriginalState
            )
    end.

-spec cancel_recovered_parallel_nodes(
    [{atom(), reference()}],
    #agent_state{}
) -> ok.
cancel_recovered_parallel_nodes([], _State) ->
    ok;
cancel_recovered_parallel_nodes([{NodeId, ExecutionId} | Rest], State) ->
    case hayata_node:whereis(State#agent_state.id, NodeId) of
        NodePid when is_pid(NodePid) ->
            _ = try
                hayata_node:cancel_execution(NodePid, ExecutionId)
            catch
                _:_ -> ok
            end,
            cancel_recovered_parallel_nodes(Rest, State);
        undefined ->
            cancel_recovered_parallel_nodes(Rest, State)
    end.

-spec continue_recovered_parallel_execution(
    map(),
    #agent_state{}
) -> {reply, term(), #agent_state{}}.
continue_recovered_parallel_execution(Transition, State) ->
    NodeIds = maps:get(node_ids, Transition),
    Results = maps:get(results, Transition),
    OrderedResults = [
        maps:get(NodeId, Results)
     || NodeId <- NodeIds
    ],
    UpdatedState = State#agent_state{
        status = running,
        active_execution = undefined,
        parallel_results = OrderedResults,
        invocation_start_time = erlang:monotonic_time(),
        timeout_ref = undefined
    },
    TimeoutRef = erlang:send_after(
        UpdatedState#agent_state.execution_timeout,
        self(),
        {invocation_timeout, UpdatedState#agent_state.invocation_id}
    ),
    TimedState = UpdatedState#agent_state{
        timeout_ref = TimeoutRef
    },
    case persist_invocation_checkpoint(TimedState) of
        ok ->
            telemetry_start(
                TimedState#agent_state.id,
                TimedState#agent_state.invocation_id
            ),
            evaluate_persisted_invocation(TimedState);
        {error, Reason} ->
            _ = erlang:cancel_timer(TimeoutRef),
            rollback_recovery_checkpoint(Reason, State)
    end.

-spec ordered_pending_tasks(map()) -> [{atom(), reference()}].
ordered_pending_tasks(Transition) ->
    Pending = maps:get(pending, Transition),
    NodeIds = maps:get(node_ids, Transition),
    [
        {NodeId, ExecutionId}
     || NodeId <- NodeIds,
        {ok, ExecutionId} <- [maps:find(NodeId, Pending)]
    ].

-spec validate_run_options(map()) ->
    {ok, pid() | undefined, boolean()} | {error, term()}.
validate_run_options(Options) ->
    case validate_run_option_keys(maps:keys(Options)) of
        ok ->
            validate_run_subscription(
                maps:get(subscriber, Options, undefined),
                maps:get(stream, Options, false)
            );
        {error, Reason} ->
            {error, Reason}
    end.

-spec validate_run_option_keys([term()]) -> ok | {error, term()}.
validate_run_option_keys([]) ->
    ok;
validate_run_option_keys([subscriber | Rest]) ->
    validate_run_option_keys(Rest);
validate_run_option_keys([stream | Rest]) ->
    validate_run_option_keys(Rest);
validate_run_option_keys([Key | _Rest]) ->
    {error, {unknown_run_option, Key}}.

-spec validate_run_subscription(term(), term()) ->
    {ok, pid() | undefined, boolean()} | {error, term()}.
validate_run_subscription(SubscriberPid, StreamEnabled)
        when is_boolean(StreamEnabled) ->
    case {SubscriberPid, StreamEnabled} of
        {undefined, false} ->
            {ok, undefined, false};
        {Pid, _Stream} when is_pid(Pid) ->
            {ok, Pid, StreamEnabled};
        {undefined, true} ->
            {error, subscriber_required_for_stream};
        _ ->
            {error, invalid_subscriber}
    end;
validate_run_subscription(_SubscriberPid, _StreamEnabled) ->
    {error, invalid_stream_option}.

-spec emit_terminal_stream_event(#agent_state{}, term()) ->
    #agent_state{}.
emit_terminal_stream_event(State, {ok, Result}) ->
    emit_stream_event(
        State,
        invocation_completed,
        #{result => Result}
    );
emit_terminal_stream_event(State, {error, Reason}) ->
    emit_stream_event(
        State,
        invocation_failed,
        #{reason => Reason}
    );
emit_terminal_stream_event(State, _Outcome) ->
    State.

-spec emit_stream_event(#agent_state{}, atom(), map()) ->
    #agent_state{}.
emit_stream_event(
    #agent_state{
        stream_enabled = true,
        stream_sequence = Sequence,
        subscription_pid = SubscriberPid,
        invocation_id = InvocationId
    } = State,
    Type,
    Data
) when is_pid(SubscriberPid) ->
    NextSequence = Sequence + 1,
    ok = hayata_stream:flush(
        SubscriberPid,
        InvocationId,
        Type,
        NextSequence,
        Data
    ),
    State#agent_state{stream_sequence = NextSequence};
emit_stream_event(State, _Type, _Data) ->
    State.

-spec node_execution_context(
    map(),
    atom(),
    reference(),
    #agent_state{}
) -> map().
node_execution_context(NodeInput, NodeId, ExecutionId, State) ->
    AgentPid = self(),
    Context = maybe_add_streamer(
        NodeInput,
        NodeId,
        ExecutionId,
        State
    ),
    LLMContext = maybe_add_llm(
        Context,
        NodeId,
        ExecutionId,
        AgentPid,
        State
    ),
    maybe_add_rag(LLMContext, State).

-spec maybe_add_streamer(
    map(),
    atom(),
    reference(),
    #agent_state{}
) -> map().
maybe_add_streamer(
    NodeInput,
    NodeId,
    ExecutionId,
    #agent_state{
        stream_enabled = true,
        subscription_pid = SubscriberPid,
        invocation_id = InvocationId
    }
) when is_pid(SubscriberPid) ->
    AgentPid = self(),
    Streamer = fun
        (PartialResult) when is_map(PartialResult) ->
            gen_server:call(
                AgentPid,
                {
                    hayata_node_partial_result,
                    InvocationId,
                    NodeId,
                    ExecutionId,
                    node_result,
                    PartialResult
                },
                5000
            );
        (_PartialResult) ->
            {error, invalid_partial_result}
    end,
    maps:put(hayata_streamer, Streamer, NodeInput);
maybe_add_streamer(NodeInput, _NodeId, _ExecutionId, _State) ->
    NodeInput.

-spec maybe_add_llm(
    map(),
    atom(),
    reference(),
    pid(),
    #agent_state{}
) -> map().
maybe_add_llm(Context, _NodeId, _ExecutionId, _AgentPid, #agent_state{llm_config = undefined}) ->
    Context;
maybe_add_llm(
    Context,
    NodeId,
    ExecutionId,
    AgentPid,
    #agent_state{
        llm_config = LLMConfig,
        conversation_config = ConversationConfig,
        invocation_id = InvocationId,
        stream_enabled = StreamEnabled
    }
) when is_map(LLMConfig) ->
    LLM = fun(Request) ->
        hayata_llm:generate(LLMConfig, Request)
    end,
    LLMStream = fun(Request) ->
        case StreamEnabled of
            true ->
                hayata_llm:generate_stream(
                    LLMConfig,
                    Request,
                    fun(Event) ->
                        gen_server:call(
                            AgentPid,
                            {
                                hayata_llm_stream_event,
                                InvocationId,
                                NodeId,
                                ExecutionId,
                                Event
                            },
                            5000
                        )
                    end
                );
            false ->
                {error, #{
                    code => unsupported_capability,
                    capability => streaming
                }}
        end
    end,
    ToolLoop = fun(Request, Tools, MaxIterations) ->
        hayata_tool_loop:run(
            LLM,
            Request,
            Tools,
            MaxIterations
        )
    end,
    Conversation = fun(Messages, Question, Overrides) ->
        ConversationOptions = merge_options(
            conversation_config_options(ConversationConfig),
            Overrides
        ),
        OptionsWithSummary = maps:put(
            conversation_summary,
            maps:get(conversation_summary, Context, undefined),
            ConversationOptions
        ),
        hayata_conversation:run(
            LLM,
            LLMConfig,
            Messages,
            Question,
            OptionsWithSummary
        )
    end,
    ConversationDefault = fun(Messages, Question) ->
        Conversation(Messages, Question, #{})
    end,
    ContextWithLLM = maps:put(hayata_llm, LLM, Context),
    ContextWithStream = maps:put(
        hayata_llm_stream,
        LLMStream,
        ContextWithLLM
    ),
    ContextWithToolLoop = maps:put(
        hayata_tool_loop,
        ToolLoop,
        ContextWithStream
    ),
    ContextWithConversation = maps:put(
        hayata_conversation,
        Conversation,
        ContextWithToolLoop
    ),
    case ConversationConfig of
        Config when is_map(Config) ->
            maps:put(
                hayata_conversation_default,
                ConversationDefault,
                ContextWithConversation
            );
        _ ->
            ContextWithConversation
    end.

-spec active_node_execution(atom(), reference(), term()) -> boolean().
active_node_execution(
    NodeId,
    ExecutionId,
    #{node_id := NodeId, execution_id := ExecutionId}
) ->
    true;
active_node_execution(
    NodeId,
    ExecutionId,
    #{
        type := parallel,
        pending := Pending
    }
) ->
    case maps:find(NodeId, Pending) of
        {ok, ExecutionId} -> true;
        _ -> false
    end;
active_node_execution(_NodeId, _ExecutionId, _ActiveExecution) ->
    false.

-spec invocation_initial_state(#agent_state{}) -> map().
invocation_initial_state(
    #agent_state{
        conversation_memory = true,
        initial_state = InitialState,
        state = CurrentState
    }
) ->
    ConversationState = maps:with(
        [messages, conversation_summary],
        CurrentState
    ),
    maps:merge(InitialState, ConversationState);
invocation_initial_state(#agent_state{initial_state = InitialState}) ->
    InitialState.

-spec public_llm_event(map(), atom()) ->
    {ok, atom(), map()} | {error, invalid_stream_event}.
public_llm_event(
    #{type := Type, generation_id := GenerationId, data := Data},
    NodeId
) when is_map(Data) ->
    case Type of
        message_started ->
            {ok, llm_message_started, llm_event_data(NodeId, GenerationId, Data)};
        content_delta ->
            {ok, llm_content_delta, llm_event_data(NodeId, GenerationId, Data)};
        tool_call_started ->
            {ok, llm_tool_call_started, llm_event_data(NodeId, GenerationId, Data)};
        tool_call_delta ->
            {ok, llm_tool_call_delta, llm_event_data(NodeId, GenerationId, Data)};
        tool_call_completed ->
            {ok, llm_tool_call_completed, llm_event_data(NodeId, GenerationId, Data)};
        message_completed ->
            {ok, llm_message_completed, llm_event_data(NodeId, GenerationId, Data)};
        generation_completed ->
            {ok, llm_generation_completed, llm_event_data(NodeId, GenerationId, Data)};
        generation_failed ->
            {ok, llm_generation_failed, llm_event_data(NodeId, GenerationId, Data)};
        _ ->
            {error, invalid_stream_event}
    end;
public_llm_event(_Event, _NodeId) ->
    {error, invalid_stream_event}.

-spec llm_event_data(atom(), term(), map()) -> map().
llm_event_data(NodeId, GenerationId, Data) ->
    Data#{
        node_id => NodeId,
        generation_id => GenerationId
    }.

-spec build_rag_function(undefined | map()) ->
    undefined | function().
build_rag_function(undefined) ->
    undefined;
build_rag_function(RagConfig) ->
    {ok, Rag} = hayata_rag:new(RagConfig),
    Rag.

-spec validate_rag_config(map()) -> ok | {error, term()}.
validate_rag_config(Config) ->
    case maps:find(rag_config, Config) of
        error ->
            ok;
        {ok, undefined} ->
            ok;
        {ok, RagConfig} ->
            case hayata_rag:validate_config(RagConfig) of
                ok ->
                    ok;
                {error, Reason} ->
                    {error, {invalid_rag_config, Reason}}
            end
    end.

-spec maybe_add_rag(map(), #agent_state{}) -> map().
maybe_add_rag(
    Context,
    #agent_state{rag_function = undefined}
) ->
    Context;
maybe_add_rag(
    Context,
    #agent_state{rag_function = Rag}
) when is_function(Rag, 2) ->
    maps:put(hayata_rag, Rag, Context).

-spec conversation_config_options(undefined | map()) -> map().
conversation_config_options(undefined) ->
    #{};
conversation_config_options(Config) when is_map(Config) ->
    Config.

-spec merge_options(map(), map()) -> map().
merge_options(Global, Overrides) ->
    maps:fold(
        fun(Key, OverrideValue, Acc) ->
            case maps:find(Key, Acc) of
                {ok, GlobalValue}
                        when is_map(GlobalValue), is_map(OverrideValue) ->
                    maps:put(
                        Key,
                        merge_options(GlobalValue, OverrideValue),
                        Acc
                    );
                _ ->
                    maps:put(Key, OverrideValue, Acc)
            end
        end,
        Global,
        Overrides
    ).

-spec validate_conversation_budget(map()) -> ok | {error, term()}.
validate_conversation_budget(ConversationConfig) ->
    case hayata_token_budget:validate_budget(
        maps:get(budget, ConversationConfig)
    ) of
        {ok, _, _, _} ->
            ok;
        {error, invalid_budget} ->
            {error, {invalid_conversation_config, invalid_budget}}
    end.
