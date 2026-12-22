defmodule MirrorNeuron.Persistence.RedisStore.UnfinishedJobs do
  @moduledoc """
  Index of the runs that periodic work still has to look at.

  Finished runs stay saved for days and each holds its whole manifest, so a
  sweep that reads them all costs more with every run. The index is a Redis hash
  of run ID to `active` or `interrupted`. Every script that changes the status
  of a run record updates it in the same step. `JobIndex` rebuilds it.
  """

  alias MirrorNeuron.Persistence.RedisStore.Connection
  alias MirrorNeuron.Persistence.RedisStore.JobIndex
  alias MirrorNeuron.Persistence.RedisStore.Keys
  alias MirrorNeuron.Persistence.RedisStore.RetentionPolicy
  alias MirrorNeuron.Persistence.RedisStore.Values

  @active "active"
  @interrupted "interrupted"

  def key, do: Keys.key("jobs", "unfinished")

  # Set once the index covers every saved run. Without it, an empty index would
  # look the same as one that was never built.
  def ready_key, do: Keys.key("jobs", "unfinished", "ready")

  @doc "The index value for a compact run summary, or an empty string for a finished run."
  def state(summary) do
    cond do
      not RetentionPolicy.terminal_status?(summary["status"]) -> @active
      summary["recovery_hint"] == "runner_interruption" -> @interrupted
      true -> ""
    end
  end

  @doc "IDs of the runs that have not reached a terminal status."
  def list_active_ids, do: list_ids([@active])

  @doc "Active runs and the failed runs whose runner was interrupted."
  def list_recoverable_ids, do: list_ids([@active, @interrupted])

  defp list_ids(states) do
    with {:ok, entries} <- entries() do
      {:ok, for({id, state} <- entries, state in states, do: id) |> Enum.sort()}
    end
  end

  defp entries do
    case read() do
      {:ok, nil} ->
        with {:ok, _repairs} <- JobIndex.repair_job_indexes(), do: read_built()

      result ->
        result
    end
  end

  defp read_built do
    case read() do
      {:ok, nil} -> {:error, "the unfinished run index is not available"}
      result -> result
    end
  end

  defp read do
    case Connection.pipeline([["EXISTS", ready_key()], ["HGETALL", key()]]) do
      {:ok, [1, fields]} when is_list(fields) ->
        {:ok, fields |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)}

      {:ok, [0, fields]} when is_list(fields) ->
        {:ok, nil}

      {:ok, results} ->
        {:error, Values.format_reason(results)}

      {:error, reason} ->
        {:error, Values.format_reason(reason)}
    end
  end
end
