%% hayata_hitl_example.erl
%%
%% Minimal sequential Human-in-the-loop example.
%%
%% Run from an Erlang shell with the project loaded:
%%   {ok, Example} = hayata_hitl_example:run().
%%   
%% Get request
%%   maps:get(request, Example).
%%
%% Resolve intervention
%% {ok, _ExecutionId} = hayata_hitl_example:resume(
%%     maps:get(agent, Example),
%%     maps:get(intervention_id, Example),
%%     #{
%%         approved => true,
%%         comment => <<"Looks good">>
%%     }
%% ).
%%
%% Wait for results
%% hayata_hitl_example:await_result(
%%    maps:get(invocation_id, Example),
%%    10000
%% ).
-module(hayata_hitl_example).

-export([
    run/0,
    resume/3,
    await_result/2,
    stop/1
]).

-spec run() -> {ok, map()} | {error, term()}.
run() ->
    Config = #{
        id => hitl_approval_example,
        state => #{},
        nodes => #{
            approval => fun approval_node/1
        },
        decision_policy => fun decision_policy/1,
        max_steps => 3,
        execution_timeout => 30000
    },
    case hayata_sup:start_agent(Config) of
        {ok, AgentSupPid} ->
            start_invocation(AgentSupPid);
        {error, Reason} ->
            {error, {agent_start_failed, Reason}}
    end.

-spec start_invocation(pid()) -> {ok, map()} | {error, term()}.
start_invocation(AgentSupPid) ->
    case hayata_agent_sup:agent(AgentSupPid) of
        {ok, AgentPid} ->
            Input = #{
                document => <<"Purchase order #PO-1001">>
            },
            Options = #{
                subscriber => self(),
                stream => true
            },
            case hayata_agent:run(AgentPid, Input, Options) of
                {ok, InvocationId} ->
                    case await_intervention(InvocationId, 5000) of
                        {ok, Intervention} ->
                            {ok, #{
                                supervisor => AgentSupPid,
                                agent => AgentPid,
                                invocation_id => InvocationId,
                                intervention_id =>
                                    maps:get(intervention_id, Intervention),
                                request => maps:get(request, Intervention)
                            }};
                        {error, Reason} ->
                            _ = hayata_sup:stop_agent(AgentSupPid),
                            {error, Reason}
                    end;
                {error, Reason} ->
                    _ = hayata_sup:stop_agent(AgentSupPid),
                    {error, {invocation_start_failed, Reason}}
            end;
        {error, Reason} ->
            _ = hayata_sup:stop_agent(AgentSupPid),
            {error, Reason}
    end.

-spec approval_node(map()) -> map() | {interrupt, map()}.
approval_node(Context) ->
    case maps:find(hayata_intervention, Context) of
        error ->
            {interrupt, #{
                kind => purchase_order_approval,
                message =>
                    <<"A human must approve this purchase order">>,
                document => maps:get(input, Context)
            }};
        {ok, #{response := Response}} ->
            #{
                approval => Response,
                document => maps:get(input, Context),
                processed => true
            }
    end.

-spec decision_policy(map()) -> term().
decision_policy(#{step := 0, input := Input}) ->
    {next, approval, Input};
decision_policy(#{step := 1, state := State}) ->
    {finish, State}.

-spec await_intervention(reference(), timeout()) ->
    {ok, map()} | {error, term()}.
await_intervention(InvocationId, Timeout) ->
    receive
        {hayata_agent_event, InvocationId,
            #{
                type := human_intervention_required,
                data := Intervention
            }} ->
            {ok, Intervention};

        {hayata_agent_event, InvocationId, Event} ->
            io:format("Agent event: ~p~n", [Event]),
            await_intervention(InvocationId, Timeout);

        {hayata_agent_result, InvocationId, Outcome} ->
            {error, {completed_without_intervention, Outcome}}
    after Timeout ->
        {error, intervention_timeout}
    end.

-spec resume(pid(), term(), term()) ->
    {ok, reference()} | {error, term()}.
resume(AgentPid, InterventionId, Response) ->
    hayata_agent:resume(AgentPid, InterventionId, Response).

-spec await_result(reference(), timeout()) ->
    {ok, term()} | {error, term()}.
await_result(InvocationId, Timeout) ->
    receive
        {hayata_agent_event, InvocationId,
            #{
                type := invocation_completed,
                data := Data
            }} ->
            io:format("Invocation completed: ~p~n", [Data]),
            await_result(InvocationId, Timeout);

        {hayata_agent_event, InvocationId, Event} ->
            io:format("Agent event: ~p~n", [Event]),
            await_result(InvocationId, Timeout);

        {hayata_agent_result, InvocationId, {ok, Result}} ->
            {ok, Result};

        {hayata_agent_result, InvocationId, {error, Reason}} ->
            {error, Reason}
    after Timeout ->
        {error, result_timeout}
    end.

-spec stop(map()) -> ok | {error, term()}.
stop(Example) ->
    hayata_sup:stop_agent(maps:get(supervisor, Example)).
