if Code.ensure_loaded?(Ecto) do
  defmodule Hayata.TaskStore.Ecto.Task do
    @moduledoc false

    use Ecto.Schema

    @primary_key false

    schema "hayata_tasks" do
      field(:task_key, :binary, primary_key: true)
      field(:status, :string)
      field(:updated_at, :integer)
      field(:checkpoint, :binary)
    end
  end
end
