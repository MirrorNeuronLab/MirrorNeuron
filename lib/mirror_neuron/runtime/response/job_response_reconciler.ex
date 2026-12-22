defmodule MirrorNeuron.Runtime.JobResponseReconciler do
  @moduledoc false
  use GenServer

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.JobResponse.Lifecycle

  @interval_ms 30_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  def reconcile_async do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, :reconcile)
    :ok
  end

  @impl true
  def init(:ok) do
    send(self(), :reconcile)
    {:ok, %{}}
  end

  @impl true
  def handle_cast(:reconcile, state) do
    {:noreply, reconcile(state), :hibernate}
  end

  @impl true
  def handle_info(:reconcile, state) do
    state = reconcile(state)
    Process.send_after(self(), :reconcile, @interval_ms)
    # Hibernating frees what the sweep read.
    {:noreply, state, :hibernate}
  end

  # Native gRPC clients can leave transport lifecycle notifications in their
  # caller's mailbox. They do not change reconciliation state or its schedule.
  def handle_info(_message, state), do: {:noreply, state}

  # The state maps a Job to the process and definition revision that the last
  # pass left in place. Only a Job that differs needs its whole definition.
  defp reconcile(current) do
    case RedisStore.list_projected_job_definitions(:response_service, &response_service/2) do
      {:ok, services} -> services |> Enum.flat_map(&reconcile_service(&1, current)) |> Map.new()
      {:error, _reason} -> current
    end
  end

  defp reconcile_service(%{"status" => status}, _current)
       when status in ["relocated", "relocation_staged"],
       do: []

  defp reconcile_service(%{"job_id" => job_id} = service, current) do
    if Lifecycle.runs_here?(service) do
      running = running(job_id, service["revision"])

      if running != [] and running == Map.take(current, [job_id]) |> Map.to_list() do
        running
      else
        with {:ok, definition} <- RedisStore.fetch_job_definition(job_id) do
          Lifecycle.ensure_started(definition)
          running(job_id, definition["revision"])
        else
          _ -> []
        end
      end
    else
      Lifecycle.ensure_started(service)
      []
    end
  end

  defp running(job_id, revision) do
    case Lifecycle.lookup(job_id) do
      {:ok, pid} -> [{job_id, {pid, revision}}]
      :error -> []
    end
  end

  defp response_service(job_id, definition) do
    %{
      "job_id" => job_id,
      "status" => definition["status"],
      "owner_node" => definition["owner_node"],
      "revision" => definition["revision"],
      "manifest" => %{"response_service" => %{"enabled" => Lifecycle.enabled?(definition)}}
    }
  end
end
