defmodule HayataHitlExample.Agent do
  use Hayata.Agent

  agent do
    id "hitl_approval_example"

    state %{}

    node "approval", context do
      case Map.get(context, :hayata_intervention) do
        nil ->
          {:interrupt,
           %{
             kind: :purchase_order_approval,
             message: "A human must approve this purchase order",
             document: context.input
           }}

        %{response: response} ->
          %{
            approval: response,
            document: context.input,
            processed: true
          }
      end
    end

    decision do
      on_step 0, context do
        next "approval", input: context.input
      end

      on_step 1, context do
        finish context.state
      end
    end

    max_steps 3
    execution_timeout 60_000
  end
end

defmodule HayataHitlExample do
  def run do
    input = %{
      document: "Purchase order #PO-1001"
    }

    with {:ok, supervisor} <-
           Hayata.Agent.start_link(HayataHitlExample.Agent.config()) do
      try do
        supervisor
        |> Hayata.Agent.stream(input, timeout: :infinity)
        |> consume(supervisor)
      after
        Hayata.Agent.stop(supervisor)
      end
    end
  end

  defp consume(stream, supervisor) do
    Enum.reduce_while(stream, {:ok, nil}, fn event, _acc ->
      IO.inspect(event, label: "Agent event")

      case event.type do
        :human_intervention_required ->
          intervention = event.data

          IO.puts("\nHuman intervention required:")
          IO.inspect(intervention.request)

          response = request_approval()

          case Hayata.Agent.resume(
                 supervisor,
                 intervention.intervention_id,
                 response
               ) do
            {:ok, execution_id} ->
              IO.inspect(execution_id, label: "Resumed execution")
              {:cont, {:ok, nil}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end

        :invocation_completed ->
          {:halt, {:ok, event.data}}

        :invocation_failed ->
          {:halt, {:error, event.data}}

        _ ->
          {:cont, {:ok, nil}}
      end
    end)
  end

  defp request_approval do
    answer =
      IO.gets("Approve purchase order? (y/n): ")
      |> String.trim()
      |> String.downcase()

    %{
      approved: answer == "y",
      comment: "Human decision"
    }
  end
end
