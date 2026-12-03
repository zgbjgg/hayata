defmodule Hayata.Agent.Stream do
  @moduledoc """
  Provides a lazy Enumerable interface for Hayata agent invocation events.

  Each enumeration starts a new agent invocation and uses an isolated
  receiver process to forward runtime events to the consumer.

  The stream emits the event maps produced by the Hayata runtime,
  including terminal events such as `:invocation_completed` and
  `:invocation_failed`.

  ## Options

    * `:timeout` - maximum inactivity period, in milliseconds, between
      consecutive events. Defaults to `30_000`. The timeout is reset
      whenever an event is received. Use `:infinity` to disable it.

  ## Errors

  Raises `Hayata.Agent.StreamError` when the invocation fails, the
  receiver process terminates unexpectedly, or the inactivity timeout
  expires.

  The receiver process is terminated when enumeration finishes or
  the consumer halts enumeration early.
  """

  @default_timeout 30_000

  @doc """
  Creates a lazy stream of events for an agent invocation.

  The invocation starts when the returned stream is enumerated.
  """
  @spec new(pid(), term(), keyword()) :: Enumerable.t()
  def new(agent_sup_pid, input, options) do
    timeout = Keyword.get(options, :timeout, @default_timeout)

    case valid_timeout?(timeout) do
      true ->
        Stream.resource(
          fn -> start_receiver(agent_sup_pid, input, timeout) end,
          &next_event/1,
          &stop_receiver/1
        )

      false ->
        raise ArgumentError,
              "expected :timeout to be a positive integer or :infinity, got: #{inspect(timeout)}"
    end
  end

  defp valid_timeout?(:infinity), do: true
  defp valid_timeout?(timeout) when is_integer(timeout) and timeout > 0, do: true
  defp valid_timeout?(_timeout), do: false

  defp start_receiver(agent_sup_pid, input, timeout) do
    owner = self()
    stream_ref = make_ref()

    {pid, monitor_ref} =
      spawn_monitor(fn ->
        receiver(owner, stream_ref, agent_sup_pid, input)
      end)

    %{
      pid: pid,
      monitor_ref: monitor_ref,
      stream_ref: stream_ref,
      timeout: timeout,
      status: :running
    }
  end

  defp receiver(owner, stream_ref, agent_sup_pid, input) do
    case Hayata.Agent.run(agent_sup_pid, input, %{
           subscriber: self(),
           stream: true
         }) do
      {:ok, invocation_id} ->
        receiver_loop(owner, stream_ref, invocation_id, nil)

      {:error, reason} ->
        send(owner, {:hayata_stream_error, stream_ref, reason})
    end
  end

  defp receiver_loop(owner, stream_ref, invocation_id, terminal_outcome) do
    receive do
      {:hayata_stream_next, ^stream_ref} ->
        case terminal_outcome do
          {:ok, _result} ->
            send(owner, {:hayata_stream_done, stream_ref})

          {:error, reason} ->
            send(owner, {:hayata_stream_error, stream_ref, reason})

          nil ->
            receive_runtime_event(owner, stream_ref, invocation_id)
        end
    end
  end

  defp receive_runtime_event(owner, stream_ref, invocation_id) do
    receive do
      {:hayata_agent_event, ^invocation_id, event} ->
        send(owner, {:hayata_stream_event, stream_ref, event})

        case terminal_event?(event) do
          true ->
            receive_terminal_result(owner, stream_ref, invocation_id)

          false ->
            receiver_loop(owner, stream_ref, invocation_id, nil)
        end

      {:hayata_agent_result, ^invocation_id, outcome} ->
        send(
          owner,
          {:hayata_stream_error, stream_ref, {:missing_terminal_event, outcome}}
        )
    end
  end

  defp receive_terminal_result(owner, stream_ref, invocation_id) do
    receive do
      {:hayata_agent_result, ^invocation_id, outcome} ->
        receiver_loop(owner, stream_ref, invocation_id, outcome)
    end
  end

  defp terminal_event?(%{type: type})
       when type in [:invocation_completed, :invocation_failed],
       do: true

  defp terminal_event?(_event), do: false

  defp next_event(%{status: :done} = state), do: {:halt, state}

  defp next_event(state) do
    send(state.pid, {:hayata_stream_next, state.stream_ref})

    receive do
      {:hayata_stream_event, ref, event}
      when ref == state.stream_ref ->
        {[event], state}

      {:hayata_stream_done, ref}
      when ref == state.stream_ref ->
        {:halt, %{state | status: :done}}

      {:hayata_stream_error, ref, reason}
      when ref == state.stream_ref ->
        raise Hayata.Agent.StreamError, reason: reason

      {:DOWN, ref, :process, pid, reason}
      when ref == state.monitor_ref and pid == state.pid ->
        raise Hayata.Agent.StreamError,
          reason: {:receiver_down, reason}
    after
      state.timeout ->
        raise Hayata.Agent.StreamError,
          reason: :inactivity_timeout
    end
  end

  defp stop_receiver(state) do
    Process.exit(state.pid, :kill)
    Process.demonitor(state.monitor_ref, [:flush])
    :ok
  end
end
