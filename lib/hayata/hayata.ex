defmodule Hayata do
  @moduledoc """
  Starts Hayata integration under an Elixir application's supervision tree.

  Add this child after the configured Ecto Repo when using the Ecto
  task store backend.

  When Ecto is configured, this module initializes the task store
  after the Repo has started. For other backends, it does nothing
  because Hayata is started automatically by OTP.
  """

  use GenServer

  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, :ok, options)
  end

  @impl true
  def init(:ok) do
    case Application.get_env(:hayata, :backend_store) do
      %{backend: Hayata.TaskStore.Ecto} ->
        start_ecto_backend()

      _configuration ->
        {:ok, %{}}
    end
  end

  defp start_ecto_backend do
    case :hayata_task_store.force_start_backend() do
      :ok ->
        {:ok, %{}}

      {:error, reason} ->
        {:stop, {:task_store_start_failed, reason}}
    end
  end
end
