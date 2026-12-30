-module(hayata_conversation_example).

-export([run/0, run/1]).

-define(TIMEOUT, 60000).

-spec run() -> {ok, [map()]} | {error, term()}.
run() ->
    run([
        <<"I need to ship a package from Mexico City to Guadalajara. What details do you need?">>,
        <<"It weighs 8 kg and measures 40 x 30 x 25 cm.">>,
        <<"I want standard ground shipping. What should I compare?">>,
        <<"Summarize the shipping requirements and your recommendation so far.">>
    ]).

-spec run([binary()]) -> {ok, [map()]} | {error, term()}.
run(Questions) when is_list(Questions) ->
    case os:getenv("OPENAI_API_KEY") of
        false ->
            {error, missing_openai_api_key};
        ApiKey ->
            case application:ensure_all_started(hayata) of
                {ok, _Started} ->
                    run_agent(list_to_binary(ApiKey), Questions);
                {error, Reason} ->
                    {error, {application_start_failed, Reason}}
            end
    end.

run_agent(ApiKey, Questions) ->
    Config = #{
        id => hayata_conversation_agent,
        state => #{messages => []},
        nodes => #{
            answer => fun answer_node/1
        },
        decision_policy => fun decision_policy/1,
        max_steps => 3,
        execution_timeout => ?TIMEOUT,
        conversation_memory => true,
        llm => #{
            adapter => hayata_openai,
            model => <<"gpt-4o-mini">>,
            provider_config => #{
                api_key => ApiKey
            }
        },
        conversation => #{
            strategy => summarize,
            max_turns => 2,
            budget => #{
                context_window_tokens => 128000,
                max_output_tokens => 8192,
                safety_margin_tokens => 1024
            },
            max_tool_iterations => 5,
            tools => [],
            summarization => #{}
        }
    },

    case hayata_sup:start_agent(Config) of
        {ok, AgentSupPid} ->
            try
                case hayata_agent_sup:agent(AgentSupPid) of
                    {ok, AgentPid} ->
                        run_questions(AgentPid, Questions, []);
                    {error, Reason} ->
                        {error, Reason}
                end
            after
                hayata_sup:stop_agent(AgentSupPid)
            end;
        {error, Reason} ->
            {error, {agent_start_failed, Reason}}
    end.

%% The node delegates conversation execution to Hayata.
%% The returned map is applied directly by the runtime.
answer_node(Context) ->
    Conversation = maps:get(hayata_conversation_default, Context),
    Messages = maps:get(messages, Context, []),
    Question = #{
        role => user,
        content => [
            #{
                type => text,
                text => maps:get(input, Context)
            }
        ]
    },

    Conversation(Messages, Question).

decision_policy(#{step := 0, input := Question}) ->
    {next, answer, Question};
decision_policy(#{step := 1, state := State}) ->
    {finish, State}.

run_questions(_AgentPid, [], Results) ->
    {ok, lists:reverse(Results)};
run_questions(AgentPid, [Question | Rest], Results) ->
    case hayata_agent:run(
        AgentPid,
        Question,
        #{subscriber => self()}
    ) of
        {ok, InvocationId} ->
            case await_result(InvocationId) of
                {ok, State} ->
                    case maps:get(conversation_error, State, undefined) of
                        undefined ->
                            print_turn(Question, State),
                            run_questions(
                                AgentPid,
                                Rest,
                                [State | Results]
                            );
                        Reason ->
                            {error, {conversation_failed, Reason}}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

await_result(InvocationId) ->
    receive
        {hayata_agent_result, InvocationId, {ok, Result}} ->
            {ok, Result};
        {hayata_agent_result, InvocationId, {error, Reason}} ->
            {error, Reason}
    after ?TIMEOUT ->
        {error, invocation_timeout}
    end.

print_turn(Question, State) ->
    io:format("~nUser: ~ts~n", [Question]),
    io:format("Assistant response:~n~p~n", [
        maps:get(response, State, undefined)
    ]),
    print_summary(maps:get(conversation_summary, State, undefined)).

print_summary(Summary) when is_binary(Summary), byte_size(Summary) > 0 ->
    io:format("Conversation summary:~n~ts~n", [Summary]);
print_summary(_Summary) ->
    ok.
