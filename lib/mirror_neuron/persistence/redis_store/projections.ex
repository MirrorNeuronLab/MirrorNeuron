defmodule MirrorNeuron.Persistence.RedisStore.Projections do
  @moduledoc """
  Small values computed from saved runs and job definitions, kept in memory.

  Periodic readers and listings need a few fields of records that hold whole
  manifests. They name a projection here, and its record is read again only after
  its version token changed. The function must depend on nothing but the record
  and data that is saved under the same token. If it could not read that data, it
  returns `{:uncached, value}` and the next call computes the value again.
  """

  use GenServer

  alias MirrorNeuron.Persistence.RedisStore.Connection
  alias MirrorNeuron.Persistence.RedisStore.Keys
  alias MirrorNeuron.Persistence.RedisStore.RecordVersions
  alias MirrorNeuron.Persistence.RedisStore.Values

  @table __MODULE__
  @chunk_size 500

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Returns `{id, result}` for every ID, in order. A result is `{:ok, value}`,
  `{:error, :not_found}` or `{:error, reason}` for an unreadable record.
  """
  def project(kind, ids, name, function) when is_function(function, 2) do
    ids
    |> Enum.chunk_every(@chunk_size)
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, chunks} ->
      case versions(kind, chunk) do
        {:ok, versions} ->
          results = Enum.map(versions, &project_record(kind, &1, name, function))
          {:cont, {:ok, [results | chunks]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, chunks} -> {:ok, chunks |> Enum.reverse() |> Enum.concat()}
      error -> error
    end
  end

  @doc "Forgets the values of every record of this kind that is not in `ids`."
  def prune(kind, ids) do
    kept = MapSet.new(ids)
    namespace = Keys.namespace()

    for [id, name] <- :ets.match(@table, {{namespace, kind, :"$1", :"$2"}, :_, :_}),
        not MapSet.member?(kept, id),
        do: :ets.delete(@table, {namespace, kind, id, name})

    :ok
  end

  # The version is read before the record. A write in between leaves the older
  # version beside the newer value, and the next call reads the record again.
  defp versions(kind, ids) do
    commands = [
      ["HMGET", RecordVersions.key(kind) | ids] | Enum.map(ids, &["EXISTS", record_key(kind, &1)])
    ]

    case Connection.pipeline(commands) do
      {:ok, [versions | exists]} when is_list(versions) ->
        {:ok, Enum.zip([ids, versions, exists])}

      {:ok, [error | _]} ->
        {:error, Values.format_reason(error)}

      {:error, reason} ->
        {:error, Values.format_reason(reason)}
    end
  end

  defp project_record(_kind, {id, _version, 0}, _name, _function), do: {id, {:error, :not_found}}

  defp project_record(kind, {id, version, 1}, name, function) do
    key = {Keys.namespace(), kind, id, name}

    case :ets.lookup(@table, key) do
      [{^key, ^version, value}] ->
        {id, {:ok, value}}

      _ ->
        case read_record(kind, id) do
          {:ok, record} -> {id, {:ok, remember(key, version, function.(id, record))}}
          error -> {id, error}
        end
    end
  end

  defp project_record(_kind, {id, _version, error}, _name, _function),
    do: {id, {:error, Values.format_reason(error)}}

  defp remember(_key, _version, {:uncached, value}), do: value

  defp remember(key, version, value) do
    :ets.insert(@table, {key, version, value})
    value
  end

  defp read_record(kind, id) do
    with {:ok, encoded} when is_binary(encoded) <-
           Connection.command(["GET", record_key(kind, id)]),
         {:ok, record} when is_map(record) <- Jason.decode(encoded) do
      {:ok, record}
    else
      {:ok, nil} -> {:error, :not_found}
      {:ok, _not_a_map} -> {:error, :invalid_record}
      {:error, reason} -> {:error, Values.format_reason(reason)}
    end
  end

  defp record_key(:job, id), do: Keys.key("job", id)
  defp record_key(:job_definition, id), do: Keys.key("job-definition", id)
end
