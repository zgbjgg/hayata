-module(hayata_summarizer).

-export([
    summarize/3,
    summarize/4,
    summarize/6
]).

-define(DEFAULT_SYSTEM_PROMPT,
    <<"You are a conversation summarizer. "
      "Maintain a concise, factual summary of the conversation. "
      "Preserve important facts, decisions, preferences, constraints, "
      "technical details, unresolved questions and relevant context. "
      "Do not invent information or discard important details. "
      "Integrate the new messages with the previous summary when one "
      "is provided. Return only the updated summary as plain text.">>).

%% @doc Summarizes conversation messages.
-spec summarize(
    function(),
    binary() | undefined,
    [map()]
) -> {ok, binary()} | {error, term()}.
summarize(LLM, PreviousSummary, Messages) ->
    summarize(LLM, PreviousSummary, Messages, #{}).

%% @doc Summarizes conversation messages using custom options.
-spec summarize(
    function(),
    binary() | undefined,
    [map()],
    map()
) -> {ok, binary()} | {error, term()}.
summarize(LLM, PreviousSummary, Messages, Options)
        when is_function(LLM, 1),
             is_list(Messages),
             is_map(Options) ->
    case validate_input(PreviousSummary, Messages) of
        ok ->
            case Messages of
                [] ->
                    {ok, PreviousSummary};
                _ ->
                    Request = build_request(
                        PreviousSummary,
                        Messages,
                        Options
                    ),
                    generate_summary(LLM, Request)
            end;
        {error, Reason} ->
            {error, Reason}
    end;
summarize(_LLM, _PreviousSummary, _Messages, _Options) ->
    {error, invalid_request}.

-spec summarize(
    function(),
    map(),
    binary() | undefined,
    [map()],
    map(),
    map()
) -> {ok, binary()} | {error, term()}.
summarize(
    LLM,
    LLMConfig,
    PreviousSummary,
    Messages,
    Options,
    Budget
) when is_function(LLM, 1),
       is_map(LLMConfig),
       is_list(Messages),
       is_map(Options),
       is_map(Budget) ->
    case validate_input(PreviousSummary, Messages) of
        ok ->
            case Messages of
                [] ->
                    {ok, PreviousSummary};
                _ ->
                    Request = build_request(
                        PreviousSummary,
                        Messages,
                        Options
                    ),

                    case hayata_token_budget:validate(
                        LLMConfig,
                        Request,
                        Budget
                    ) of
                        {ok, _BudgetResult} ->
                            generate_summary(LLM, Request);
                        {error, Reason} ->
                            {error, Reason}
                    end
            end;
        {error, Reason} ->
            {error, Reason}
    end;
summarize(
    _LLM,
    _LLMConfig,
    _PreviousSummary,
    _Messages,
    _Options,
    _Budget
) ->
    {error, invalid_request}.

-spec validate_input(binary() | undefined, [map()]) ->
    ok | {error, term()}.
validate_input(undefined, []) ->
    {error, empty_input};
validate_input(Summary, Messages)
        when is_binary(Summary), is_list(Messages) ->
    case lists:all(fun is_map/1, Messages) of
        true ->
            ok;
        false ->
            {error, invalid_messages}
    end;
validate_input(undefined, Messages) when is_list(Messages) ->
    case lists:all(fun is_map/1, Messages) of
        true ->
            ok;
        false ->
            {error, invalid_messages}
    end;
validate_input(_Summary, _Messages) ->
    {error, invalid_summary}.

-spec build_request(binary() | undefined, [map()], map()) -> map().
build_request(PreviousSummary, Messages, Options) ->
    SystemPrompt = maps:get(
        system_prompt,
        Options,
        ?DEFAULT_SYSTEM_PROMPT
    ),
    SystemMessage = #{
        role => system,
        content => [#{type => text, text => SystemPrompt}]
    },
    PromptMessages = case PreviousSummary of
        Summary when is_binary(Summary), byte_size(Summary) > 0 ->
            [
                #{
                    role => developer,
                    content => [
                        #{
                            type => text,
                            text => <<"Previous conversation summary:\n",
                                Summary/binary>>
                        }
                    ]
                }
                | Messages
            ];
        _ ->
            Messages
    end,

    #{
        messages => [SystemMessage | PromptMessages]
    }.

-spec generate_summary(function(), map()) ->
    {ok, binary()} | {error, term()}.
generate_summary(LLM, Request) ->
    try LLM(Request) of
        {ok, Response} ->
            extract_summary(Response);
        {error, Reason} ->
            {error, Reason};
        _Other ->
            {error, invalid_llm_response}
    catch
        _Class:_Reason ->
            {error, llm_call_failed}
    end.

extract_summary(#{
    message := #{
        role := assistant,
        content := Content
    } = Message,
    finish_reason := stop
}) when is_list(Content), Content =/= [] ->
    case maps:get(tool_calls, Message, []) of
        [] ->
            case extract_text(Content, []) of
                {ok, Summary} when byte_size(Summary) > 0 ->
                    {ok, Summary};
                _ ->
                    {error, empty_summary}
            end;
        _ ->
            {error, invalid_llm_response}
    end;
extract_summary(_Response) ->
    {error, invalid_llm_response}.

-spec extract_text([map()], [binary()]) ->
    {ok, binary()} | {error, invalid_summary}.
extract_text([#{type := text, text := Text} | Rest], Acc)
        when is_binary(Text) ->
    extract_text(Rest, [Text | Acc]);
extract_text([_Block | Rest], Acc) ->
    extract_text(Rest, Acc);
extract_text([], Acc) ->
    {ok, iolist_to_binary(lists:reverse(Acc))}.
