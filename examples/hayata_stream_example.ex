
defmodule HayataStreamExample.Agent do
  use Hayata.Agent

  agent do
    id "streaming_example"

    state %{}

    node "streaming_node", context do
      streamer = context.hayata_streamer

      IO.puts("Node started processing.")

      :ok = streamer.(%{chunk: "Hello"})
      Process.sleep(500)

      :ok = streamer.(%{chunk: " from"})
      Process.sleep(500)

      :ok = streamer.(%{chunk: " Hayata!"})

      %{answer: "Hello from Hayata!"}
    end

    decision do
      on_step 0 do
        next "streaming_node", input: %{}
      end

      on_step 1, context do
        finish context.state
      end
    end

    max_steps 3
    execution_timeout 5_000
  end
end

defmodule HayataStreamExample do
  def run do
    case Hayata.Agent.start_link(HayataStreamExample.Agent.config()) do
      {:ok, supervisor_pid} ->
        run_agent(supervisor_pid)

      {:error, reason} ->
        {:error, {:agent_start_failed, reason}}
    end
  end

  defp run_agent(supervisor_pid) do
    try do
      supervisor_pid
      |> Hayata.Agent.stream(%{input: "Start streaming"})
      |> Enum.each(&print_event/1)

      :ok
    rescue
      error in Hayata.Agent.StreamError ->
        IO.inspect(error.reason, label: "Stream failed")
        {:error, error.reason}
    after
      Hayata.Agent.stop(supervisor_pid)
    end
  end

  defp print_event(%{type: :invocation_completed, data: data} = event) do
    print_event_details(event)
    IO.inspect(Map.get(data, :result), label: "Final result")
  end

  defp print_event(%{type: :invocation_failed} = event) do
    print_event_details(event)
    IO.puts("Invocation failed.")
  end

  defp print_event(event) do
    print_event_details(event)
  end

  defp print_event_details(event) do
    IO.puts("[#{event.sequence}] #{event.type}: #{inspect(event.data)}")
  end
end
