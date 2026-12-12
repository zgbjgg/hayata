defmodule HayataParallelHitlExample.Agent do
  use Hayata.Agent

  agent do
    id "parallel_hitl_example"

    state %{}

    node "approval", context do
      input = context.input

      case Map.get(context, :hayata_intervention) do
        nil ->
          {:interrupt,
           %{
             type: :document_approval,
             message: "Please approve this document",
             document_id: input.document_id
           }}

        %{response: response} ->
          %{
            approval: response,
            document_id: input.document_id,
            processed_by: :approval
          }
      end
    end

    node "enrichment", context do
      input = context.input

      %{
        document_id: input.document_id,
        metadata: %{
          source: "automatic_enrichment",
          enriched: true
        },
        processed_by: :enrichment
      }
    end

    decision do
      on_step 0, context do
        parallel ["approval", "enrichment"], input: context.input
      end

      on_step 2, context do
        [approval, enrichment] = context.parallel_results

        finish %{
          approval: approval,
          enrichment: enrichment
        }
      end
    end

    max_steps 5
    execution_timeout 60_000
  end
end

defmodule HayataParallelHitlExample do
  def run do
    input = %{
      document_id: "DOC-001",
      document: "Document awaiting approval"
    }

    with {:ok, supervisor} <-
           Hayata.Agent.start_link(
             HayataParallelHitlExample.Agent.config()
           ) do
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
      IO.gets("Approve document? (y/n): ")
      |> String.trim()
      |> String.downcase()

    %{
      approved: answer == "y",
      comment: "Human decision"
    }
  end
end
