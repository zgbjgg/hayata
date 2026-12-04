if Code.ensure_loaded?(Ecto) do
  defmodule Hayata.TaskStore.Ecto.Invocation do
    @moduledoc false

    use Ecto.Schema

    @primary_key false

    schema "hayata_invocations" do
      field(:agent_id, :binary, primary_key: true)
      field(:invocation_id, :binary, primary_key: true)
      field(:status, :string)
      field(:updated_at, :integer)
      field(:checkpoint, :binary)
    end
  end
end
