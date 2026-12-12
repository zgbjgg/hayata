%% hayata_hitl_example.erl
%%
%% Minimal parallel Human-in-the-loop example.
%%
%% Run from an Erlang shell with the project loaded:
%%   {ok, Example} = hayata_parallel_hitl_example:run().
%%   
%% Get request
%%   maps:get(request, Example).
%%
%% Resolve intervention
%% {ok, _ExecutionId} = hayata_parallel_hitl_example:resume(
%%     maps:get(agent, Example),
%%     maps:get(intervention_id, Example),
%%     #{
%%         approved => true,
%%         comment => <<"Approved">>
%%     }
%% ).
%%
%% Wait for results
%% hayata_parallel_hitl_example:await_result(
%%    maps:get(invocation_id, Example),
%%    10000
%% ).
-module(hayata_parallel_hitl_example).

-export([
    run/0,
    resume/3,
    await_intervention/2,
    await_result/2,
    stop/1
]).

run() ->
    Config = #{
        id => parallel_hitl_example,
        state => #{},
        nodes => #{
            approval => fun approval_node/1,
            enrichment => fun enrichment_node/1
        },
        decision_policy => fun decision_policy/1,
        max_steps => 5,
        execution_timeout => 30000
    },

    {ok, AgentSup} = hayata_sup:start_agent(Config),
    {ok, Agent} = hayata_agent_sup:agent(AgentSup),

    Input = #{
        document_id => <<"DOC-001">>,
        document => <<"Document awaiting approval">>
    },

    {ok, InvocationId} =
        hayata_agent:run(
            Agent,
            Input,
            #{subscriber => self(), stream => true}
        ),

    case await_intervention(InvocationId, 10000) of
        {ok, Intervention} ->
            {ok, #{
                agent => Agent,
                supervisor => AgentSup,
                invocation_id => InvocationId,
                intervention_id =>
                    maps:get(intervention_id, Intervention),
                request => maps:get(request, Intervention)
            }};
        Error ->
            hayata_sup:stop_agent(AgentSup),
            Error
    end.

decision_policy(Context) ->
    case maps:get(step, Context) of
        0 ->
            {next, [approval, enrichment], maps:get(input, Context)};

        2 ->
            [Approval, Enrichment] =
                maps:get(parallel_results, Context),

            {finish, #{
                approval => Approval,
                enrichment => Enrichment
            }};

        Step ->
            erlang:error({unexpected_policy_step, Step, Context})
    end.

approval_node(Context) ->
    Input = maps:get(input, Context),

    case maps:get(hayata_intervention, Context, undefined) of
        undefined ->
            timer:sleep(500),
            {interrupt, #{
                type => document_approval,
                message => <<"Please approve this document">>,
                document_id => maps:get(document_id, Input)
            }};

        #{response := Response} ->
            #{
                approval => Response,
                document_id => maps:get(document_id, Input),
                processed_by => approval
            }
    end.

enrichment_node(Context) ->
    Input = maps:get(input, Context),

    #{
        document_id => maps:get(document_id, Input),
        metadata => #{
            source => <<"automatic_enrichment">>,
            enriched => true
        },
        processed_by => enrichment
    }.

await_intervention(InvocationId, Timeout) ->
    receive
        {hayata_agent_event, InvocationId, #{
            type := human_intervention_required,
            data := Intervention
        }} ->
            {ok, Intervention};

        {hayata_agent_event, InvocationId, Event} ->
            io:format("Event: ~p~n", [Event]),
            await_intervention(InvocationId, Timeout);

        {hayata_agent_result, InvocationId, Outcome} ->
            {error, {completed_before_intervention, Outcome}}
    after Timeout ->
        {error, intervention_timeout}
    end.

resume(Agent, InterventionId, Response) ->
    hayata_agent:resume(Agent, InterventionId, Response).

await_result(InvocationId, Timeout) ->
    receive
        {hayata_agent_event, InvocationId, #{
            type := invocation_completed
        } = Event} ->
            io:format("Completed event: ~p~n", [Event]),
            await_result(InvocationId, Timeout);

        {hayata_agent_event, InvocationId, Event} ->
            io:format("Event: ~p~n", [Event]),
            await_result(InvocationId, Timeout);

        {hayata_agent_result, InvocationId, {ok, Result}} ->
            {ok, Result};

        {hayata_agent_result, InvocationId, {error, Reason}} ->
            {error, Reason}
    after Timeout ->
        {error, result_timeout}
    end.

stop(Example) ->
    hayata_sup:stop_agent(maps:get(supervisor, Example)).
