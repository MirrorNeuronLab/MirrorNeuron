defmodule MirrorNeuron.Operations.Runner do
  @moduledoc false

  # Operations.Recovery starts a new runner for an open operation. A restart by the
  # supervisor would repeat a finished one until the supervisor itself gives up.
  use GenServer, restart: :temporary

  alias MirrorNeuron.Operations
  alias MirrorNeuron.Persistence.OperationStore

  @runner_ttl_ms 30_000
  @renew_interval_ms 10_000

  def start_link(operation_id) do
    GenServer.start_link(__MODULE__, operation_id)
  end

  @impl true
  def init(operation_id) do
    owner = "#{Node.self()}:#{System.unique_integer([:positive])}"

    case OperationStore.claim_runner(operation_id, owner, @runner_ttl_ms) do
      :ok ->
        send(self(), :run)
        {:ok, %{operation_id: operation_id, owner: owner, task: nil}}

      {:error, :claimed} ->
        :ignore

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_info(:run, state) do
    task =
      Task.Supervisor.async_nolink(MirrorNeuron.Runtime.RecoveryTaskSupervisor, fn ->
        run(state.operation_id, state.owner)
      end)

    Process.send_after(self(), :renew, @renew_interval_ms)
    {:noreply, %{state | task: task}}
  end

  def handle_info(:renew, state) do
    case OperationStore.renew_runner(state.operation_id, state.owner, @runner_ttl_ms) do
      :ok ->
        Process.send_after(self(), :renew, @renew_interval_ms)
        {:noreply, state}

      _ ->
        # Another runner takes over, so this one must not go on with the items.
        Task.shutdown(state.task, :brutal_kill)
        {:stop, :normal, state}
    end
  end

  def handle_info({ref, _result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    OperationStore.release_runner(state.operation_id, state.owner)
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %Task{ref: ref}} = state) do
    OperationStore.release_runner(state.operation_id, state.owner)
    {:stop, :normal, state}
  end

  defp run(operation_id, owner) do
    with {:ok, operation} <- OperationStore.fetch(operation_id),
         false <- OperationStore.terminal?(operation),
         {:ok, operation} <- mark_running(operation, owner) do
      opts = operation_opts(operation)
      limit = Operations.max_concurrency(operation["kind"])

      Task.Supervisor.async_stream_nolink(
        MirrorNeuron.Runtime.RecoveryTaskSupervisor,
        OperationStore.pending_targets(operation),
        fn target -> run_item(operation_id, owner, operation["kind"], target, opts) end,
        max_concurrency: limit,
        ordered: false,
        timeout: :infinity
      )
      |> Stream.run()

      finalize(operation_id, owner)
    else
      true -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp mark_running(%{"status" => "pending"} = operation, owner) do
    with {:ok, next} <-
           OperationStore.update(operation["operation_id"], owner, fn current ->
             current
             |> Map.put("status", "running")
             |> Map.put("started_at", current["started_at"] || timestamp())
           end) do
      _ = OperationStore.append_event(next["operation_id"], %{"type" => "operation_started"})
      {:ok, next}
    end
  end

  defp mark_running(operation, _owner), do: {:ok, operation}

  # An item whose start or result can't be saved stays pending, so a later runner takes it.
  defp run_item(operation_id, owner, kind, target, opts) do
    with {:ok, _item, _event} <- OperationStore.start_item(operation_id, owner, target) do
      execute_item(operation_id, owner, kind, target, opts)
    end
  end

  defp execute_item(operation_id, owner, kind, target, opts) do
    case Operations.execute(kind, target, opts) do
      {status, result, error} ->
        OperationStore.finish_item(
          operation_id,
          owner,
          target,
          to_string(status),
          result,
          error
        )

      other ->
        OperationStore.finish_item(operation_id, owner, target, "failed", %{}, inspect(other))
    end
  rescue
    error ->
      OperationStore.finish_item(
        operation_id,
        owner,
        target,
        "failed",
        %{},
        Exception.message(error)
      )
  catch
    kind, reason ->
      OperationStore.finish_item(
        operation_id,
        owner,
        target,
        "failed",
        %{},
        "#{kind}: #{inspect(reason)}"
      )
  end

  defp finalize(operation_id, owner) do
    with {:ok, operation} <- OperationStore.fetch(operation_id) do
      counters = OperationStore.counters(operation)

      status =
        cond do
          OperationStore.pending_targets(operation) != [] -> "waiting"
          counters["failed"] > 0 -> "completed_with_failures"
          true -> "completed"
        end

      event_type = if status == "waiting", do: "operation_deferred", else: "operation_completed"

      with {:ok, next} <-
             OperationStore.update(operation_id, owner, fn current ->
               current
               |> Map.put("status", status)
               |> Map.put("counters", counters)
               |> maybe_completed_at(status)
             end) do
        OperationStore.append_event(operation_id, %{
          "type" => event_type,
          "status" => status,
          "counters" => next["counters"]
        })
      end
    end
  end

  defp maybe_completed_at(operation, "waiting"), do: operation
  defp maybe_completed_at(operation, _status), do: Map.put(operation, "completed_at", timestamp())

  defp operation_opts(operation) do
    operation
    |> Map.take(["node_name", "node", "reason", "dry_run", "deadline_ms", "ignore_system_jobs"])
    |> Enum.map(fn {key, value} -> {String.to_existing_atom(key), value} end)
  rescue
    ArgumentError -> []
  end

  defp timestamp,
    do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end
