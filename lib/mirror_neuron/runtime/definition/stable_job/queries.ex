defmodule MirrorNeuron.Runtime.StableJob.Queries do
  @moduledoc "Definition and run discovery with compact pagination and authoritative run status."

  alias MirrorNeuron.Runtime.Page
  alias MirrorNeuron.Persistence.RedisStore

  def get(job_id), do: RedisStore.fetch_job_definition(job_id)

  def list(opts \\ []) do
    with {:ok, definitions} <- RedisStore.list_job_definitions() do
      hidden = hidden_statuses(Keyword.get(opts, :include_archived, false))
      {:ok, Enum.reject(definitions, &(&1["status"] in hidden))}
    end
  end

  defp hidden_statuses(true), do: ["relocated", "relocation_staged"]
  defp hidden_statuses(_include_archived), do: ["archived" | hidden_statuses(true)]

  # The definition fields that decide who serves a Job and which Runs it lists.
  @routing_fields ~w(status owner_node historical_run_ids run_ids)

  @doc "The status and owner of a definition, without reading its manifest each time."
  def ownership(job_id) do
    with {:ok, routing} <- routing(job_id), do: {:ok, Map.take(routing, ~w(status owner_node))}
  end

  @doc """
  Lists compact definitions. `function.(definition)` must keep `job_id`, `status`
  and `created_at`. Its result is reused until the definition changes.
  """
  def list_page(name, function, opts \\ []) do
    include_archived = Keyword.get(opts, :include_archived, false)

    with {:ok, definitions} <-
           RedisStore.list_projected_job_definitions(name, fn _id, value -> function.(value) end) do
      definitions
      |> Enum.reject(&(&1["status"] in hidden_statuses(include_archived)))
      |> Page.paginate(
        opts,
        "jobs",
        %{"include_archived" => include_archived},
        &{&1["created_at"] || "", &1["job_id"] || ""}
      )
    end
  end

  def list_runs(job_id) do
    with {:ok, definition} <- get(job_id) do
      definition
      |> run_ids()
      |> Enum.reduce_while({:ok, []}, fn run_id, {:ok, runs} ->
        case RedisStore.fetch_job(run_id) do
          {:ok, run} ->
            {_summary, run} = observed_run(run, job_id, run_id)
            {:cont, {:ok, [run | runs]}}

          {:error, _missing} ->
            {:cont, {:ok, runs}}
        end
      end)
      |> then(fn {:ok, runs} -> {:ok, Enum.reverse(runs)} end)
    end
  end

  @doc """
  Lists compact runs. `function.(run)` must keep `run_id`, `submitted_at` and
  `started_at`. Its result is reused until the run changes.
  """
  def list_runs_page(job_id, name, function, opts \\ []) do
    project = fn run_id, run ->
      case observed_run(run, job_id, run_id) do
        {:current, run} -> function.(run)
        # Without its summary the run may show an older status.
        {:unavailable, run} -> {:uncached, function.(run)}
      end
    end

    with {:ok, routing} <- routing(job_id),
         {:ok, results} <- RedisStore.project_jobs(run_ids(routing), name, project) do
      # A listed run can expire before its definition is updated.
      runs = for {_run_id, {:ok, run}} <- results, do: run
      paginate_runs(runs, job_id, opts)
    end
  end

  defp routing(job_id) do
    RedisStore.project_job_definition(job_id, :routing, fn _id, definition ->
      Map.take(definition, @routing_fields)
    end)
  end

  defp run_ids(definition),
    do: (definition["historical_run_ids"] || []) ++ (definition["run_ids"] || [])

  defp observed_run(run, job_id, run_id) do
    {state, run} =
      case RedisStore.fetch_job_summary(run_id) do
        {:ok, summary} ->
          {:current, Map.merge(run, Map.take(summary, ~w(status updated_at running_time)))}

        _ ->
          {:unavailable, run}
      end

    {state, normalize_run(run, job_id, run_id)}
  end

  def paginate_runs(runs, job_id, opts) do
    Page.paginate(
      runs,
      opts,
      "job-runs:#{job_id}",
      %{"job_id" => job_id},
      &{&1["submitted_at"] || &1["started_at"] || "", &1["run_id"] || ""}
    )
  end

  defp normalize_run(run, job_id, run_id) do
    run
    |> Map.put("job_id", job_id)
    |> Map.put("run_id", run_id)
    |> Map.put_new("attempt_id", "#{run_id}:#{Map.get(run, "attempt", 1)}")
  end
end
