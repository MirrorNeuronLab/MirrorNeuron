defmodule MirrorNeuron.Runtime.JobResponseReconciler do
  @moduledoc false
  use GenServer

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.JobResponse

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
    reconcile()
    {:noreply, state, :hibernate}
  end

  @impl true
  def handle_info(:reconcile, state) do
    reconcile()
    Process.send_after(self(), :reconcile, @interval_ms)
    # Hibernating frees what the sweep read.
    {:noreply, state, :hibernate}
  end

  # Native gRPC clients can leave transport lifecycle notifications in their
  # caller's mailbox. They do not change reconciliation state or its schedule.
  def handle_info(_message, state), do: {:noreply, state}

  defp reconcile do
    RedisStore.reduce_job_definitions(:ok, fn definition, :ok ->
      unless definition["status"] in ["relocated", "relocation_staged"],
        do: JobResponse.ensure_started(definition)

      :ok
    end)
  end
end
