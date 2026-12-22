defmodule MirrorNeuron.Persistence.RedisStore.JobIndex do
  @moduledoc "Repairs job discovery indexes from durable root records."

  alias MirrorNeuron.Persistence.JobSummary
  alias MirrorNeuron.Persistence.RedisStore.Connection
  alias MirrorNeuron.Persistence.RedisStore.Keys
  alias MirrorNeuron.Persistence.RedisStore.RecoveryIndex
  alias MirrorNeuron.Persistence.RedisStore.UnfinishedJobs
  alias MirrorNeuron.Persistence.RedisStore.Values

  @jobs_set "jobs"

  def repair_recovery_indexes do
    with {:ok, job_repair} <- repair_job_indexes(),
         {:ok, eval_repair} <- RecoveryIndex.repair_recovery_eval_indexes(),
         :ok <- Connection.wait_for_replicas() do
      {:ok,
       job_repair
       |> Map.put(:repaired_agents, 0)
       |> Map.put(:removed_stale_agents, 0)
       |> Map.merge(eval_repair)}
    end
  end

  @doc "Repairs the run ID set and the unfinished run index, reading one run at a time."
  def repair_job_indexes do
    with {:ok, redis_keys} <- Connection.scan_keys(Keys.key("job", "*")),
         {:ok, indexed} <- command(["SMEMBERS", Keys.key(@jobs_set)]),
         {:ok, unfinished} <- command(["HKEYS", UnfinishedJobs.key()]),
         root_ids = Enum.flat_map(redis_keys, &Keys.root_job_id_from_key/1),
         {:ok, repairs} <- repair_jobs(Enum.uniq(root_ids ++ indexed ++ unfinished)),
         {:ok, "OK"} <- command(["SET", UnfinishedJobs.ready_key(), "1"]) do
      {:ok, repairs}
    end
  end

  defp repair_jobs(job_ids) do
    empty = %{repaired_jobs: 0, removed_stale_jobs: 0, repaired_unfinished_jobs: 0}

    Enum.reduce_while(job_ids, {:ok, empty}, fn job_id, {:ok, repairs} ->
      case repair_job(job_id) do
        {:ok, {added, removed, reindexed}} ->
          {:cont,
           {:ok,
            %{
              repaired_jobs: repairs.repaired_jobs + added,
              removed_stale_jobs: repairs.removed_stale_jobs + removed,
              repaired_unfinished_jobs: repairs.repaired_unfinished_jobs + reindexed
            }}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp repair_job(job_id) do
    with {:ok, encoded} <- command(["GET", Keys.key("job", job_id)]) do
      # The digest ties the repair to the record it was read from. A run that
      # changed in between has already indexed itself.
      digest = if encoded, do: Base.encode16(:crypto.hash(:sha, encoded), case: :lower), else: ""

      {valid, state} =
        case Jason.decode(encoded || "") do
          {:ok, job} when is_map(job) ->
            {"1", UnfinishedJobs.state(JobSummary.build(job_id, job))}

          _missing_or_corrupt ->
            {"0", ""}
        end

      write_indexes(job_id, digest, valid, state)
    end
  end

  defp write_indexes(job_id, digest, valid, state) do
    script = """
    local encoded = redis.call('GET', KEYS[1])
    if (encoded and redis.sha1hex(encoded) or '') ~= ARGV[1] then return {0, 0, 0} end
    local added, removed, reindexed = 0, 0, 0
    if ARGV[3] == '1' then
      added = redis.call('SADD', KEYS[2], ARGV[2])
    else
      removed = redis.call('SREM', KEYS[2], ARGV[2])
    end
    if ARGV[4] == '' then
      reindexed = redis.call('HDEL', KEYS[3], ARGV[2])
    elseif redis.call('HGET', KEYS[3], ARGV[2]) ~= ARGV[4] then
      redis.call('HSET', KEYS[3], ARGV[2], ARGV[4])
      reindexed = 1
    end
    return {added, removed, reindexed}
    """

    args = [Keys.key("job", job_id), Keys.key(@jobs_set), UnfinishedJobs.key()]

    with {:ok, counts} <-
           command(["EVAL", script, "3"] ++ args ++ [digest, job_id, valid, state]),
         do: {:ok, List.to_tuple(counts)}
  end

  defp command(args) do
    case Connection.command(args) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, Values.format_reason(reason)}
    end
  end
end
