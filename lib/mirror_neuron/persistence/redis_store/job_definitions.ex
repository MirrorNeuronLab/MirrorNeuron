defmodule MirrorNeuron.Persistence.RedisStore.JobDefinitions do
  @moduledoc "Stable job definitions and conditional revision updates."

  alias MirrorNeuron.Persistence.RedisStore.Connection
  alias MirrorNeuron.Persistence.RedisStore.Keys
  alias MirrorNeuron.Persistence.RedisStore.Projections
  alias MirrorNeuron.Persistence.RedisStore.RecordVersions
  alias MirrorNeuron.Persistence.RedisStore.Results
  alias MirrorNeuron.Persistence.RedisStore.Values

  @job_definitions_set "job-definitions"

  @doc """
  Persists a stable job definition independently from execution records.

  Execution records use `job:<run_id>`. Stable definitions use
  `job-definition:<job_id>` so the two identities cannot overwrite one another.
  """
  def persist_job_definition(job_id, definition) when is_map(definition) do
    with :ok <- Values.validate_identifier("job_id", job_id) do
      definition =
        definition
        |> Values.stringify_map()
        |> Map.put("job_id", job_id)
        |> Map.put_new("created_at", Values.timestamp())
        |> Map.put("updated_at", Values.timestamp())

      with {:ok, results} <-
             Connection.transaction([
               ["SET", Keys.key("job-definition", job_id), Jason.encode!(definition)],
               ["SADD", Keys.key(@job_definitions_set), job_id],
               ["HSET", RecordVersions.key(:job_definition), job_id, RecordVersions.new()]
             ]),
           :ok <- Results.expect_no_redis_errors(results),
           :ok <- Connection.wait_for_replicas() do
        {:ok, definition}
      else
        {:error, reason} -> {:error, Values.format_reason(reason)}
      end
    end
  end

  def persist_job_definition(_job_id, _definition),
    do: {:error, "job definition must be an object"}

  @doc false
  def create_job_definition(job_id, definition) when is_map(definition) do
    with :ok <- Values.validate_identifier("job_id", job_id),
         {:ok, result} <-
           Connection.command([
             "EVAL",
             """
             if redis.call('EXISTS', KEYS[1]) == 1 then return 0 end
             redis.call('SET', KEYS[1], ARGV[1])
             redis.call('SADD', KEYS[2], ARGV[2])
             redis.call('HSET', KEYS[3], ARGV[2], ARGV[3])
             return 1
             """,
             "3",
             Keys.key("job-definition", job_id),
             Keys.key(@job_definitions_set),
             RecordVersions.key(:job_definition),
             Jason.encode!(definition),
             job_id,
             RecordVersions.new()
           ]) do
      case result do
        1 -> with :ok <- Connection.wait_for_replicas(), do: {:ok, definition}
        0 -> {:error, :job_already_exists}
        _ -> {:error, :invalid_definition_store_result}
      end
    end
  end

  @doc false
  def compare_job_definition(job_id, revision, definition) when is_map(definition) do
    with :ok <- Values.validate_identifier("job_id", job_id),
         {:ok, result} <-
           Connection.command([
             "EVAL",
             """
             local prior = redis.call('GET', KEYS[1])
             if not prior or tonumber(cjson.decode(prior).revision) ~= tonumber(ARGV[1]) then return 0 end
             redis.call('SET', KEYS[1], ARGV[2])
             redis.call('HSET', KEYS[2], ARGV[3], ARGV[4])
             return 1
             """,
             "2",
             Keys.key("job-definition", job_id),
             RecordVersions.key(:job_definition),
             to_string(revision),
             Jason.encode!(definition),
             job_id,
             RecordVersions.new()
           ]) do
      case result do
        1 -> with :ok <- Connection.wait_for_replicas(), do: {:ok, definition}
        0 -> {:error, :revision_mismatch}
        _ -> {:error, :invalid_definition_store_result}
      end
    end
  end

  def fetch_job_definition(job_id) do
    with :ok <- Values.validate_identifier("job_id", job_id) do
      case Connection.command(["GET", Keys.key("job-definition", job_id)]) do
        {:ok, nil} -> {:error, "job #{job_id} was not found"}
        {:ok, contents} -> Jason.decode(contents)
        {:error, reason} -> {:error, Values.format_reason(reason)}
      end
    end
  end

  def job_definition_exists?(job_id) do
    with :ok <- Values.validate_identifier("job_id", job_id) do
      case Connection.command(["EXISTS", Keys.key("job-definition", job_id)]) do
        {:ok, 0} -> {:ok, false}
        {:ok, "0"} -> {:ok, false}
        {:ok, _count} -> {:ok, true}
        {:error, reason} -> {:error, Values.format_reason(reason)}
      end
    end
  end

  def list_job_definitions do
    with {:ok, job_ids} <- list_job_definition_ids() do
      job_ids
      |> Enum.reduce_while({:ok, []}, fn job_id, {:ok, definitions} ->
        case fetch_job_definition(job_id) do
          {:ok, definition} -> {:cont, {:ok, [definition | definitions]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, definitions} -> {:ok, Enum.reverse(definitions)}
        error -> error
      end
    end
  end

  @doc """
  Lists `function.(job_id, definition)` for every definition.

  A definition holds its whole manifest. Periodic work and listings use this to
  read a definition again only after it changed; see `Projections`.
  """
  def list_projected_job_definitions(name, function) do
    with {:ok, job_ids} <- list_job_definition_ids(),
         :ok <- Projections.prune(:job_definition, job_ids),
         {:ok, results} <- Projections.project(:job_definition, job_ids, name, function) do
      Enum.reduce_while(results, {:ok, []}, fn
        {_job_id, {:ok, value}}, {:ok, values} -> {:cont, {:ok, [value | values]}}
        {_job_id, {:error, :not_found}}, acc -> {:cont, acc}
        {_job_id, error}, _acc -> {:halt, error}
      end)
      |> case do
        {:ok, values} -> {:ok, Enum.reverse(values)}
        error -> error
      end
    end
  end

  def project_job_definition(job_id, name, function) do
    with :ok <- Values.validate_identifier("job_id", job_id),
         {:ok, [{^job_id, result}]} <-
           Projections.project(:job_definition, [job_id], name, function) do
      if result == {:error, :not_found},
        do: {:error, "job #{job_id} was not found"},
        else: result
    end
  end

  defp list_job_definition_ids do
    case Connection.command(["SMEMBERS", Keys.key(@job_definitions_set)]) do
      {:ok, job_ids} -> {:ok, Enum.sort(job_ids)}
      {:error, reason} -> {:error, Values.format_reason(reason)}
    end
  end

  def delete_job_definition(job_id) do
    with :ok <- Values.validate_identifier("job_id", job_id),
         {:ok, results} <-
           Connection.transaction([
             ["DEL", Keys.key("job-definition", job_id)],
             ["SREM", Keys.key(@job_definitions_set), job_id],
             ["HDEL", RecordVersions.key(:job_definition), job_id]
           ]),
         :ok <- Results.expect_no_redis_errors(results),
         :ok <- Connection.wait_for_replicas() do
      :ok
    else
      {:error, reason} -> {:error, Values.format_reason(reason)}
    end
  end
end
