if Code.ensure_loaded?(Ecto) do
  defmodule Hayata.TaskStore.Ecto do
    @moduledoc """
    Ecto-based backend for Hayata task storage.

    The application using Hayata owns and supervises the Ecto Repo.
    Hayata only uses the configured Repo and never starts or stops it.
    """

    @behaviour :hayata_task_store_backend

    import Ecto.Query

    alias Hayata.TaskStore.Ecto.Invocation
    alias Hayata.TaskStore.Ecto.Task

    @repo_key {__MODULE__, :repo}

    @impl true
    def start_mode, do: :deferred

    @impl true
    def init(options) when is_map(options) do
      case Map.fetch(options, :repo) do
        {:ok, repo} when is_atom(repo) ->
          initialize(repo)

        _ ->
          {:error, :invalid_repo}
      end
    end

    def init(_options), do: {:error, :invalid_options}

    @impl true
    def terminate do
      :persistent_term.erase(@repo_key)
      :ok
    end

    @impl true
    def create_invocation(agent_id, checkpoint) when is_map(checkpoint) do
      using_repo(fn repo ->
        create_invocation(repo, agent_id, checkpoint)
      end)
    end

    @impl true
    def get_invocation(agent_id, invocation_id) do
      using_repo(fn repo ->
        query =
          from(invocation in Invocation,
            where:
              invocation.agent_id == ^:erlang.term_to_binary(agent_id) and
                invocation.invocation_id == ^:erlang.term_to_binary(invocation_id)
          )

        query
        |> repo.one()
        |> decode_invocation()
      end)
    end

    @impl true
    def save_invocation(checkpoint) when is_map(checkpoint) do
      using_repo(fn repo ->
        save_invocation(repo, checkpoint)
      end)
    end

    @impl true
    def get_active_invocation(agent_id) do
      using_repo(fn repo ->
        query =
          from(invocation in Invocation,
            where:
              invocation.agent_id == ^:erlang.term_to_binary(agent_id) and
                invocation.status == "running",
            order_by: [desc: invocation.updated_at],
            limit: 1
          )

        query
        |> repo.one()
        |> decode_invocation()
      end)
    end

    @impl true
    def get_task(key) do
      using_repo(fn repo ->
        key
        |> :erlang.term_to_binary()
        |> then_get_task(repo)
      end)
    end

    @impl true
    def claim_task(key, metadata) when is_map(metadata) do
      using_repo(fn repo ->
        repo.transaction(fn ->
          claim_task_transaction(repo, key, metadata)
        end)
        |> transaction_result()
      end)
    end

    @impl true
    def save_task_result(key, result) do
      using_repo(fn repo ->
        repo.transaction(fn ->
          save_task_result_transaction(repo, key, result)
        end)
        |> transaction_result()
      end)
    end

    # ---------------------------------------------------------------------------
    # Initialization
    # ---------------------------------------------------------------------------

    defp initialize(repo) do
      case ensure_dependencies(repo) do
        :ok ->
          case initialize_tables(repo) do
            :ok ->
              :persistent_term.put(@repo_key, repo)
              :ok

            {:error, _reason} = error ->
              error
          end

        {:error, _reason} = error ->
          error
      end
    end

    defp ensure_dependencies(repo) do
      modules = [
        Ecto.Adapters.SQL,
        Ecto.Query,
        repo
      ]

      functions = [
        {Ecto.Adapters.SQL, :query, 3},
        {repo, :transaction, 1},
        {repo, :rollback, 1},
        {repo, :insert_all, 3},
        {repo, :update_all, 3},
        {repo, :one, 1},
        {repo, :get, 2}
      ]

      modules_loaded =
        Enum.all?(modules, fn module ->
          case :code.ensure_loaded(module) do
            {:module, _} -> true
            {:error, _reason} -> false
          end
        end)

      functions_available =
        Enum.all?(functions, fn {module, function, arity} ->
          function_exported?(module, function, arity)
        end)

      validate_dependencies(modules_loaded, functions_available)
    end

    defp validate_dependencies(true, true), do: :ok

    defp validate_dependencies(_modules_loaded, _functions_available) do
      {:error, :ecto_dependencies_unavailable}
    end

    defp initialize_tables(repo) do
      statements = [
        """
        CREATE TABLE IF NOT EXISTS hayata_invocations (
          agent_id BYTEA NOT NULL,
          invocation_id BYTEA NOT NULL,
          status TEXT NOT NULL,
          updated_at BIGINT NOT NULL,
          checkpoint BYTEA NOT NULL,
          PRIMARY KEY (agent_id, invocation_id)
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS hayata_tasks (
          task_key BYTEA PRIMARY KEY,
          status TEXT NOT NULL,
          updated_at BIGINT NOT NULL,
          checkpoint BYTEA NOT NULL
        )
        """,
        """
        CREATE INDEX IF NOT EXISTS hayata_invocations_active_idx
        ON hayata_invocations (agent_id, updated_at DESC)
        WHERE status = 'running'
        """
      ]

      Enum.reduce_while(statements, :ok, fn statement, :ok ->
        execute_ddl(repo, statement)
      end)
    end

    defp execute_ddl(repo, statement) do
      case Ecto.Adapters.SQL.query(repo, statement, []) do
        {:ok, _result} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end

    # ---------------------------------------------------------------------------
    # Invocations
    # ---------------------------------------------------------------------------

    defp create_invocation(repo, agent_id, checkpoint) do
      case Map.fetch(checkpoint, :invocation_id) do
        {:ok, invocation_id} ->
          now = System.system_time(:millisecond)

          checkpoint =
            checkpoint
            |> Map.put(:agent_id, agent_id)
            |> Map.put(:status, :running)
            |> Map.put(:updated_at, now)
            |> Map.put(:version, 1)

          attrs = %{
            agent_id: :erlang.term_to_binary(agent_id),
            invocation_id: :erlang.term_to_binary(invocation_id),
            status: "running",
            updated_at: now,
            checkpoint: :erlang.term_to_binary(checkpoint)
          }

          repo.insert_all(
            Invocation,
            [attrs],
            on_conflict: :nothing,
            conflict_target: [:agent_id, :invocation_id]
          )
          |> invocation_insert_result()

        :error ->
          {:error, :invalid_checkpoint}
      end
    end

    defp invocation_insert_result({1, _}), do: {:ok, :created}
    defp invocation_insert_result({0, _}), do: {:ok, :existing}

    defp decode_invocation(nil), do: {:error, :not_found}

    defp decode_invocation(invocation) do
      {:ok, :erlang.binary_to_term(invocation.checkpoint)}
    end

    defp save_invocation(repo, checkpoint) do
      case {
        Map.fetch(checkpoint, :agent_id),
        Map.fetch(checkpoint, :invocation_id)
      } do
        {{:ok, agent_id}, {:ok, invocation_id}} ->
          updated_at = System.system_time(:millisecond)
          status = Map.get(checkpoint, :status, :running)

          n_checkpoint =
            checkpoint
            |> Map.put(:status, status)
            |> Map.put(:updated_at, updated_at)
            |> Map.put(:version, 1)

          attrs = %{
            agent_id: :erlang.term_to_binary(agent_id),
            invocation_id: :erlang.term_to_binary(invocation_id),
            status: status_text(status),
            updated_at: updated_at,
            checkpoint: :erlang.term_to_binary(n_checkpoint)
          }

          repo.insert_all(
            Invocation,
            [attrs],
            on_conflict: {:replace, [:status, :updated_at, :checkpoint]},
            conflict_target: [:agent_id, :invocation_id]
          )

          :ok

        _ ->
          {:error, :invalid_checkpoint}
      end
    end

    # ---------------------------------------------------------------------------
    # Tasks
    # ---------------------------------------------------------------------------

    defp then_get_task(encoded_key, repo) do
      Task
      |> repo.get(encoded_key)
      |> decode_task()
    end

    defp decode_task(nil), do: {:error, :not_found}

    defp decode_task(task) do
      {:ok, :erlang.binary_to_term(task.checkpoint)}
    end

    defp claim_task_transaction(repo, key, metadata) do
      now = System.system_time(:millisecond)

      checkpoint =
        metadata
        |> Map.put(:status, :running)
        |> Map.put(:updated_at, now)
        |> Map.put(:version, 1)

      attrs = %{
        task_key: :erlang.term_to_binary(key),
        status: "running",
        updated_at: now,
        checkpoint: :erlang.term_to_binary(checkpoint)
      }

      repo.insert_all(
        Task,
        [attrs],
        on_conflict: :nothing,
        conflict_target: [:task_key]
      )
      |> claim_insert_result(repo, key)
    end

    defp claim_insert_result({inserted, _}, repo, key) do
      case lock_task(repo, key) do
        {:ok, task} ->
          claim_locked_task(inserted, task)

        {:error, reason} ->
          repo.rollback(reason)
      end
    end

    defp claim_locked_task(1, _task), do: {:ok, :execute}

    defp claim_locked_task(0, %Task{
           status: "completed",
           checkpoint: checkpoint
         }) do
      checkpoint
      |> :erlang.binary_to_term()
      |> completed_task_result()
    end

    defp claim_locked_task(0, _task) do
      {:error, :task_execution_uncertain}
    end

    defp completed_task_result(%{result: result}) do
      {:ok, {:completed, result}}
    end

    defp completed_task_result(_checkpoint) do
      {:error, :task_execution_uncertain}
    end

    defp lock_task(repo, key) do
      query =
        from(task in Task,
          where: task.task_key == ^:erlang.term_to_binary(key),
          lock: "FOR UPDATE"
        )

      case repo.one(query) do
        nil -> {:error, :not_found}
        task -> {:ok, task}
      end
    end

    defp save_task_result_transaction(repo, key, result) do
      now = System.system_time(:millisecond)

      attrs = %{
        task_key: :erlang.term_to_binary(key),
        status: "running",
        updated_at: now,
        checkpoint: :erlang.term_to_binary(%{})
      }

      repo.insert_all(
        Task,
        [attrs],
        on_conflict: :nothing,
        conflict_target: [:task_key]
      )

      case lock_task(repo, key) do
        {:ok, task} ->
          update_task_result(repo, task, key, result, now)

        {:error, reason} ->
          repo.rollback(reason)
      end
    end

    defp update_task_result(repo, task, key, result, now) do
      existing_checkpoint = :erlang.binary_to_term(task.checkpoint)

      updated_checkpoint =
        existing_checkpoint
        |> Map.put(:status, :completed)
        |> Map.put(:result, result)
        |> Map.put(:completed_at, now)
        |> Map.put(:updated_at, now)
        |> Map.put(:version, 1)

      query =
        from(stored_task in Task,
          where: stored_task.task_key == ^:erlang.term_to_binary(key)
        )

      repo.update_all(
        query,
        set: [
          status: "completed",
          updated_at: now,
          checkpoint: :erlang.term_to_binary(updated_checkpoint)
        ]
      )
      |> task_update_result(repo)
    end

    defp task_update_result({1, _}, _repo), do: :ok

    defp task_update_result({0, _}, repo) do
      repo.rollback(:not_found)
    end

    # ---------------------------------------------------------------------------
    # Shared helpers
    # ---------------------------------------------------------------------------

    defp transaction_result({:ok, result}), do: result
    defp transaction_result({:error, reason}), do: {:error, reason}

    defp using_repo(callback) do
      @repo_key
      |> :persistent_term.get(nil)
      |> execute_with_repo(callback)
    end

    defp execute_with_repo(nil, _callback), do: {:error, :not_initialized}

    defp execute_with_repo(repo, callback) do
      callback.(repo)
    rescue
      exception ->
        {:error, {:store_exception, exception}}
    catch
      kind, reason ->
        {:error, {:store_exception, kind, reason}}
    end

    defp status_text(status) when is_atom(status), do: Atom.to_string(status)
    defp status_text(status) when is_binary(status), do: status
    defp status_text(status), do: to_string(status)
  end
end
