defmodule MirrorNeuron.Runtime.Idempotency do
  @moduledoc false

  use GenServer

  @table :mirror_neuron_idempotency_v1
  @ttl_ms 86_400_000
  @maximum 10_000
  @unknown {:receipt, {:error, :idempotency_outcome_unknown}}

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{}}
  end

  def run(_scope, key, _payload, operation) when key in [nil, ""], do: operation.()

  def run(scope, key, payload, operation) when is_binary(key) do
    fingerprint = :crypto.hash(:sha256, :erlang.term_to_binary(payload))
    reserve({scope, key}, fingerprint, operation)
  end

  # Keep the operation in its request process. Only the short reservation and
  # publication steps run on the server, so unrelated keys can make progress.
  defp reserve(key, fingerprint, operation) do
    case GenServer.call(__MODULE__, {:reserve, key, fingerprint}, :infinity) do
      :execute ->
        result =
          try do
            operation.()
          rescue
            exception ->
              finish(key, :retry)
              reraise exception, __STACKTRACE__
          catch
            kind, reason ->
              # The caller can catch an exit or throw and keep running.
              finish(key, @unknown)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        finish(key, {:receipt, result})
        result

      :retry ->
        reserve(key, fingerprint, operation)

      {:receipt, result} ->
        result
    end
  end

  defp finish(key, outcome) do
    :ok = GenServer.call(__MODULE__, {:finish, key, outcome}, :infinity)
  end

  @impl true
  def handle_call({:reserve, key, fingerprint}, {pid, _} = from, pending) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{^key, ^fingerprint, result, expiry}] when expiry > now ->
        {:reply, {:receipt, result}, pending}

      [{^key, _, _, expiry}] when expiry > now ->
        conflict(pending)

      _ ->
        case pending do
          %{^key => %{fingerprint: ^fingerprint, owner: ^pid}} ->
            {:reply, {:receipt, {:error, :idempotency_in_progress}}, pending}

          %{^key => %{fingerprint: ^fingerprint} = entry} ->
            {:noreply, Map.put(pending, key, %{entry | waiters: [from | entry.waiters]})}

          %{^key => _} ->
            conflict(pending)

          _ ->
            ref = Process.monitor(pid, tag: {:owner_down, key})
            entry = %{owner: pid, ref: ref, fingerprint: fingerprint, waiters: []}
            {:reply, :execute, Map.put(pending, key, entry)}
        end
    end
  end

  def handle_call({:finish, key, outcome}, {pid, _}, pending) do
    case pending do
      %{^key => %{owner: ^pid} = entry} ->
        Process.demonitor(entry.ref, [:flush])
        {:reply, :ok, settle(pending, key, entry, outcome)}

      _ ->
        {:reply, {:error, :not_owner}, pending}
    end
  end

  @impl true
  def handle_info({{:owner_down, key}, ref, :process, pid, _reason}, pending) do
    case pending do
      %{^key => %{owner: ^pid, ref: ^ref} = entry} ->
        # An exit can follow a committed external effect. Never invent a
        # success or reapply it while this uncertain outcome is retained.
        {:noreply, settle(pending, key, entry, @unknown)}

      _ ->
        {:noreply, pending}
    end
  end

  defp conflict(pending), do: {:reply, {:receipt, {:error, :idempotency_key_reused}}, pending}

  defp settle(pending, key, entry, outcome) do
    if match?({:receipt, _}, outcome) do
      {:receipt, result} = outcome
      now = System.monotonic_time(:millisecond)
      :ets.insert(@table, {key, entry.fingerprint, result, now + @ttl_ms})

      if :ets.info(@table, :size) > @maximum do
        prune(@table, now)
        trim(@table)
      end
    end

    Enum.each(entry.waiters, &GenServer.reply(&1, outcome))
    Map.delete(pending, key)
  end

  defp prune(table, now) do
    :ets.select_delete(table, [{{:_, :_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
  end

  defp trim(table) do
    overflow = :ets.info(table, :size) - @maximum

    if overflow > 0 do
      table
      |> :ets.tab2list()
      |> Enum.sort_by(&elem(&1, 3))
      |> Enum.take(overflow)
      |> Enum.each(fn {key, _, _, _} -> :ets.delete(table, key) end)
    end
  end
end
