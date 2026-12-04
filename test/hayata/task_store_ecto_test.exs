if Code.ensure_loaded?(Ecto) and Code.ensure_loaded?(Ecto.Adapters.Postgres) do
  defmodule Hayata.TaskStore.EctoTestRepo do
    use Ecto.Repo,
      otp_app: :hayata,
      adapter: Ecto.Adapters.Postgres
  end

  defmodule Hayata.TaskStore.EctoTest do
    use ExUnit.Case, async: false

    alias Hayata.TaskStore.Ecto, as: Store
    alias Hayata.TaskStore.EctoTestRepo, as: Repo

    setup_all do
      database_url =
        System.get_env(
          "HAYATA_TEST_DATABASE_URL",
          "ecto://postgres:postgres@localhost/hayata"
        )

      {:ok, repo_pid} = Repo.start_link(url: database_url, pool_size: 10)

      on_exit(fn ->
        Store.terminate()
        stop_repo(repo_pid)
      end)

      :ok
    end

    defp stop_repo(repo_pid) do
      case Process.alive?(repo_pid) do
        true -> GenServer.stop(repo_pid)
        false -> :ok
      end
    end

    setup do
      :ok = Store.init(%{repo: Repo})
      :ok
    end

    describe "start_mode/0" do
      test "returns deferred" do
        assert Store.start_mode() == :deferred
      end
    end

    describe "init/1" do
      test "rejects missing repo" do
        assert Store.init(%{}) == {:error, :invalid_repo}
      end

      test "rejects a non-atom repo" do
        assert Store.init(%{repo: "not_a_repo"}) ==
                 {:error, :invalid_repo}
      end

      test "rejects non-map options" do
        assert Store.init([]) == {:error, :invalid_options}
      end

      test "initializes the configured repo" do
        assert Store.init(%{repo: Repo}) == :ok
      end
    end

    describe "invocations" do
      test "creates and retrieves an invocation" do
        agent_id = make_ref()
        invocation_id = make_ref()

        checkpoint = %{
          invocation_id: invocation_id,
          input: %{prompt: "hello"},
          state: %{counter: 1},
          version: 99
        }

        assert Store.create_invocation(agent_id, checkpoint) ==
                 {:ok, :created}

        assert {:ok, stored} =
                 Store.get_invocation(agent_id, invocation_id)

        assert stored.agent_id == agent_id
        assert stored.invocation_id == invocation_id
        assert stored.input == %{prompt: "hello"}
        assert stored.state == %{counter: 1}
        assert stored.status == :running
        assert stored.version == 1
        assert is_integer(stored.updated_at)
      end

      test "does not replace an existing invocation" do
        agent_id = make_ref()
        invocation_id = make_ref()

        first = %{
          invocation_id: invocation_id,
          input: :first
        }

        second = %{
          invocation_id: invocation_id,
          input: :second
        }

        assert Store.create_invocation(agent_id, first) ==
                 {:ok, :created}

        assert Store.create_invocation(agent_id, second) ==
                 {:ok, :existing}

        assert {:ok, stored} =
                 Store.get_invocation(agent_id, invocation_id)

        assert stored.input == :first
      end

      test "rejects a checkpoint without invocation_id" do
        assert Store.create_invocation(make_ref(), %{input: :hello}) ==
                 {:error, :invalid_checkpoint}
      end

      test "returns not_found for a missing invocation" do
        assert Store.get_invocation(make_ref(), make_ref()) ==
                 {:error, :not_found}
      end

      test "updates an existing invocation" do
        agent_id = make_ref()
        invocation_id = make_ref()

        assert Store.create_invocation(agent_id, %{
                 invocation_id: invocation_id,
                 state: %{counter: 1}
               }) == {:ok, :created}

        updated = %{
          agent_id: agent_id,
          invocation_id: invocation_id,
          state: %{counter: 2},
          status: :running,
          current_step: 2,
          updated_at: 1,
          version: 99
        }

        assert Store.save_invocation(updated) == :ok

        assert {:ok, stored} =
                 Store.get_invocation(agent_id, invocation_id)

        assert stored.state == %{counter: 2}
        assert stored.current_step == 2
        assert stored.status == :running
        assert stored.version == 1
        assert stored.updated_at != 1
        assert is_integer(stored.updated_at)
      end

      test "rejects an invocation without identity" do
        assert Store.save_invocation(%{state: %{}}) ==
                 {:error, :invalid_checkpoint}
      end

      test "returns the active invocation for an agent" do
        agent_id = make_ref()
        invocation_id = make_ref()

        assert Store.create_invocation(agent_id, %{
                 invocation_id: invocation_id,
                 state: %{}
               }) == {:ok, :created}

        assert {:ok, active} = Store.get_active_invocation(agent_id)

        assert active.agent_id == agent_id
        assert active.invocation_id == invocation_id
        assert active.status == :running
      end

      test "does not return completed invocations as active" do
        agent_id = make_ref()
        invocation_id = make_ref()

        assert Store.create_invocation(agent_id, %{
                 invocation_id: invocation_id,
                 state: %{}
               }) == {:ok, :created}

        assert {:ok, checkpoint} =
                 Store.get_invocation(agent_id, invocation_id)

        assert Store.save_invocation(%{
                 checkpoint
                 | status: :completed
               }) == :ok

        assert Store.get_active_invocation(agent_id) ==
                 {:error, :not_found}
      end

      test "does not return another agent's invocation" do
        agent_id = make_ref()
        other_agent_id = make_ref()

        assert Store.create_invocation(agent_id, %{
                 invocation_id: make_ref(),
                 state: %{}
               }) == {:ok, :created}

        assert Store.get_active_invocation(other_agent_id) ==
                 {:error, :not_found}
      end
    end

    describe "tasks" do
      test "returns not_found for a missing task" do
        assert Store.get_task(make_ref()) == {:error, :not_found}
      end

      test "claims a new task for execution" do
        task_key = make_ref()

        assert Store.claim_task(task_key, %{input: :hello, version: 99}) ==
                 {:ok, :execute}

        assert {:ok, checkpoint} = Store.get_task(task_key)

        assert checkpoint.status == :running
        assert checkpoint.input == :hello
        assert checkpoint.version == 1
        assert is_integer(checkpoint.updated_at)
      end

      test "does not claim an already running task" do
        task_key = make_ref()

        assert Store.claim_task(task_key, %{}) == {:ok, :execute}

        assert Store.claim_task(task_key, %{}) ==
                 {:error, :task_execution_uncertain}
      end

      test "saves and retrieves a task result" do
        task_key = make_ref()
        result = {:ok, %{processed: true}}

        assert Store.save_task_result(task_key, result) == :ok

        assert {:ok, checkpoint} = Store.get_task(task_key)

        assert checkpoint.status == :completed
        assert checkpoint.result == result
        assert is_integer(checkpoint.completed_at)
        assert is_integer(checkpoint.updated_at)
        assert checkpoint.version == 1
      end

      test "preserves existing task metadata when saving the result" do
        task_key = make_ref()
        result = {:ok, %{value: 84}}

        assert Store.claim_task(task_key, %{
                 input: %{value: 42},
                 custom_metadata: :preserved
               }) == {:ok, :execute}

        assert Store.save_task_result(task_key, result) == :ok

        assert {:ok, checkpoint} = Store.get_task(task_key)

        assert checkpoint.input == %{value: 42}
        assert checkpoint.custom_metadata == :preserved
        assert checkpoint.status == :completed
        assert checkpoint.result == result
        assert checkpoint.version == 1
      end

      test "returns the completed result when claiming a completed task" do
        task_key = make_ref()
        result = {:ok, %{done: true}}

        assert Store.save_task_result(task_key, result) == :ok

        assert Store.claim_task(task_key, %{}) ==
                 {:ok, {:completed, result}}
      end

      test "only one concurrent claimant gets execution ownership" do
        task_key = make_ref()

        results =
          1..8
          |> Elixir.Task.async_stream(
            fn _ ->
              Store.claim_task(task_key, %{})
            end,
            max_concurrency: 8,
            timeout: 15_000
          )
          |> Enum.map(fn {:ok, result} -> result end)

        assert Enum.count(results, &(&1 == {:ok, :execute})) == 1

        assert Enum.count(
                 results,
                 &(&1 == {:error, :task_execution_uncertain})
               ) == 7
      end

      test "returns task_execution_uncertain when completed task has no result" do
        task_key = make_ref()
        now = System.system_time(:millisecond)

        checkpoint = %{
          status: :completed,
          version: 1
        }

        {1, nil} =
          Repo.insert_all(
            Hayata.TaskStore.Ecto.Task,
            [
              %{
                task_key: :erlang.term_to_binary(task_key),
                status: "completed",
                updated_at: now,
                checkpoint: :erlang.term_to_binary(checkpoint)
              }
            ]
          )

        assert Store.claim_task(task_key, %{}) ==
                 {:error, :task_execution_uncertain}
      end
    end

    describe "terminate/0" do
      test "clears the configured repo" do
        assert Store.terminate() == :ok

        assert Store.get_task(make_ref()) ==
                 {:error, :not_initialized}
      end
    end
  end
end
