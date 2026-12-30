defmodule HayataConversationExample.Agent do
  use Hayata.Agent

  agent do
    id "hayata_conversation_agent"

    state %{
      messages: []
    }

    conversation_memory true

    llm %{
      adapter: :hayata_openai,
      model: "gpt-4o-mini",
      provider_config: %{
        api_key: System.get_env("OPENAI_API_KEY")
      }
    }

    conversation %{
      strategy: :summarize,
      max_turns: 2,
      budget: %{
        context_window_tokens: 128_000,
        max_output_tokens: 8_192,
        safety_margin_tokens: 1_024
      },
      max_tool_iterations: 5,
      tools: [],
      summarization: %{}
    }

    node "answer", context do
      conversation = context.hayata_conversation_default
      messages = Map.get(context, :messages, [])

      question = %{
        role: :user,
        content: [
          %{
            type: :text,
            text: context.input
          }
        ]
      }

      conversation.(messages, question)
    end

    decision do
      on_step 0, context do
        next "answer", input: context.input
      end

      on_step 1, context do
        finish context.state
      end
    end

    max_steps 3
    execution_timeout 60_000
  end
end

defmodule HayataConversationExample do
  def run do
    run([
      "I need to ship a package from Mexico City to Guadalajara. What details do you need?",
      "It weighs 8 kg and measures 40 x 30 x 25 cm.",
      "I want standard ground shipping. What should I compare?",
      "Summarize the shipping requirements and your recommendation so far."
    ])
  end

  def run(questions) when is_list(questions) do
    case System.get_env("OPENAI_API_KEY") do
      nil ->
        {:error, :missing_openai_api_key}

      "" ->
        {:error, :missing_openai_api_key}

      _api_key ->
        case Application.ensure_all_started(:hayata) do
          {:ok, _started} ->
            run_agent(questions)

          {:error, reason} ->
            {:error, {:application_start_failed, reason}}
        end
    end
  end

  defp run_agent(questions) do
    case Hayata.Agent.start_link(HayataConversationExample.Agent.config()) do
      {:ok, supervisor} ->
        try do
          run_questions(supervisor, questions, [])
        after
          Hayata.Agent.stop(supervisor)
        end

      {:error, reason} ->
        {:error, {:agent_start_failed, reason}}
    end
  end

  defp run_questions(_supervisor, [], results) do
    {:ok, Enum.reverse(results)}
  end

  defp run_questions(supervisor, [question | rest], results) do
    case Hayata.Agent.run(supervisor, question, %{subscriber: self()}) do
      {:ok, invocation_id} ->
        case await_result(invocation_id) do
          {:ok, state} ->
            case Map.get(state, :conversation_error, :undefined) do
              :undefined ->
                print_turn(question, state)
                run_questions(supervisor, rest, [state | results])

              reason ->
                {:error, {:conversation_failed, reason}}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp await_result(invocation_id) do
    receive do
      {:hayata_agent_result, ^invocation_id, {:ok, result}} ->
        {:ok, result}

      {:hayata_agent_result, ^invocation_id, {:error, reason}} ->
        {:error, reason}
    after
      60_000 ->
        {:error, :invocation_timeout}
    end
  end

  defp print_turn(question, state) do
    IO.puts("\nUser: #{question}")
    IO.inspect(Map.get(state, :response), label: "Assistant response")

    case Map.get(state, :conversation_summary, :undefined) do
      summary when is_binary(summary) and byte_size(summary) > 0 ->
        IO.puts("Conversation summary:")
        IO.puts(summary)

      _ ->
        :ok
    end
  end
end
