defmodule MirrorNeuron.Sandbox.WitModelWait do
  @moduledoc "Observe suspended WIT calls and durable approval continuations without guest compute."
  alias MirrorNeuron.ModelServices.Commands
  alias MirrorNeuron.Runner.CommandBudget
  alias MirrorNeuron.Runner.Native.Beacons

  @poll_ms 2_000
  @max_wait_ms 86_400_000

  def bind(command, nil), do: command
  def bind(command, id), do: Map.put(command, "observation_id", id)

  @doc """
  Report one human wait, bounded by the interaction's own deadline.

  A suspended guest cannot emit its own beacon, so without this the workflow
  supervisor would count the reviewer's time as a step that stopped working.
  """
  def announce_wait(runner, ref, %{"id" => id, "expires_at" => expiry}) when is_integer(expiry) do
    timeout = expiry - System.system_time(:millisecond)
    wait_id = Base.encode16(:crypto.hash(:sha256, id), case: :lower)
    send(runner, {:wit_model_status, ref, {:waiting, wait_id, timeout}})
    :ok
  end

  def announce_wait(_runner, _ref, _record), do: :ok

  def run_wait(runner, ref, beacon_timeout, invoke) do
    run(runner, ref, nil, beacon_timeout, fn _ -> invoke.() end)
  end

  def run(runner, ref, sdk_node, beacon_timeout, invoke) do
    id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    status = %{"kind" => "wit_model_status", "observation_id" => id}
    task = Task.async(fn -> invoke_model(invoke, id) end)

    try do
      result =
        await(task, sdk_node, status, runner, ref, max(1, min(@poll_ms, div(beacon_timeout, 3))))

      outcome = if match?({:ok, _}, result), do: "completed", else: "failed"
      send(runner, {:wit_model_status, ref, {:finished, outcome}})
      result
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  defp invoke_model(invoke, id) do
    invoke.(id)
  rescue
    _ -> {:error, :model_request_failed}
  catch
    :exit, _ -> {:error, :model_request_failed}
  end

  defp await(task, sdk_node, status, runner, ref, interval) do
    case Task.yield(task, interval) do
      {:ok, result} ->
        result

      {:exit, _} ->
        {:error, :model_request_failed}

      nil ->
        result =
          if is_nil(sdk_node),
            do: {:ok, %{"pending" => true}},
            else:
              if(sdk_node == node(),
                do: Commands.job_response_command(status, {:at_most, interval}),
                else:
                  :rpc.call(
                    sdk_node,
                    Commands,
                    :job_response_command,
                    [status, {:at_most, interval}],
                    interval + 1_000
                  )
              )

        case result do
          {:ok, %{"pending" => true} = snapshot} ->
            send(runner, {:wit_model_status, ref, snapshot})

          _ ->
            :ok
        end

        await(task, sdk_node, status, runner, ref, interval)
    end
  end

  def observe(%{wasm_pid: _} = state, {:waiting, id, timeout}, now) when timeout > 0 do
    state
    |> Map.put(:wit_wait, id)
    |> progress(
      "waiting",
      %{"wait_id" => id, "wait_timeout_ms" => min(timeout, @max_wait_ms)},
      now
    )
  end

  def observe(state, %{"pending" => true} = status, now) do
    state
    |> Map.put(:last_wit_check_at, now)
    |> Map.put(:wit_pending, true)
    |> preparation(status["preparation"], now)
  end

  def observe(%{wit_pending: true} = state, {:finished, outcome}, now) do
    state
    |> Map.put(:last_wit_check_at, now)
    |> Map.delete(:wit_pending)
    |> finish(outcome, now)
    |> resume(now)
  end

  def observe(%{wit_wait: _} = state, {:finished, _}, now), do: resume(state, now)

  def observe(state, {:skill, operation, name, commit}, now) do
    receipt = %{"skill" => name, "commit" => commit, "origin" => "catalog"}
    event(state, "agent_skill_#{operation}ed", receipt, now)
  end

  def observe(state, _, _), do: state

  defp resume(%{wit_wait: _} = state, now),
    do: state |> Map.delete(:wit_wait) |> progress("working", %{}, now)

  defp resume(state, _), do: state

  # Runner and guest share one increasing sequence, so neither can replay the other.
  defp progress(state, status, extra, now) do
    count = Map.get(state, :host_progress, 0) + 1
    sequence = count + Map.get(state, :guest_progress, 0)
    extra = Map.merge(extra, %{"pid" => state.wasm_pid, "progress_sequence" => sequence})
    payload = Beacons.beacon_payload(state, status, "agent", now, extra)
    Beacons.emit_beacon_event(state, :agent_beacon, payload)

    state
    |> Map.merge(%{host_progress: count, sequence: state.sequence + 1})
    |> Map.update!(:budget, &CommandBudget.observe(&1, :agent_beacon, payload, now))
  end

  defp preparation(state, snapshot, now) do
    previous = state[:wit_preparation]
    current = receipt(snapshot)

    cond do
      previous == current ->
        state

      previous && (is_nil(current) or previous["preparation_id"] != current["preparation_id"]) ->
        state
        |> finish("completed", now)
        |> preparation(current, now)

      current ->
        type =
          if previous, do: "runtime_preparation_progress", else: "runtime_preparation_started"

        state |> event(type, current, now) |> Map.put(:wit_preparation, current)
    end
  end

  defp finish(%{wit_preparation: receipt} = state, outcome, now) do
    phase = if outcome == "completed", do: "ready", else: "failed"

    state
    |> event(
      "runtime_preparation_finished",
      Map.merge(receipt, %{"status" => outcome, "phase" => phase, "percent" => nil}),
      now
    )
    |> Map.delete(:wit_preparation)
  end

  defp finish(state, _, _), do: state

  defp receipt(
         %{"preparation_id" => id, "timeout_ms" => ms, "purpose" => purpose, "phase" => phase} =
           value
       )
       when is_binary(id) and byte_size(id) in 1..128 and is_integer(ms) and ms in 1..86_400_000 and
              purpose in ["llm", "embedding", "skill"] and
              phase in ["preparing", "downloading", "loading", "waiting"] do
    percent = value["percent"]

    receipt = %{
      "preparation_id" => id,
      "timeout_ms" => ms,
      "kind" => if(purpose == "skill", do: "dependencies", else: "model"),
      "purpose" => purpose,
      "phase" => phase,
      "percent" => if(is_number(percent) and percent >= 0 and percent <= 100, do: percent)
    }

    if value["timeout_policy"] == "download_inactivity" do
      bytes = value["current_bytes"]

      Map.merge(receipt, %{
        "timeout_policy" => "download_inactivity",
        "current_bytes" => if(is_integer(bytes) and bytes >= 0, do: bytes)
      })
    else
      receipt
    end
  end

  defp receipt(_), do: nil

  defp event(state, type, receipt, now) do
    attempt = state.budget.step["current_attempt"]["attempt_id"]

    payload =
      Beacons.agent_event_payload(state, Map.put(receipt, "attempt_id", attempt))
      |> Map.put("source", "runtime")

    Beacons.emit_beacon_event(state, type, payload)
    %{state | budget: CommandBudget.observe(state.budget, type, payload, now)}
  end
end
