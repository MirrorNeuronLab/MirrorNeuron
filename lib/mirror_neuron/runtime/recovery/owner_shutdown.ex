defmodule MirrorNeuron.Runtime.OwnerShutdown do
  @moduledoc "Requests a final bounded checkpoint while the local coordinators and store are live."
  require Logger

  def checkpoint_local_runs do
    registry = MirrorNeuron.DistributedRegistry

    if Process.whereis(registry) do
      registry
      |> Horde.Registry.select([{{{:job, :_}, :"$1", :_}, [], [:"$1"]}])
      |> Enum.filter(&(node(&1) == node()))
      |> Task.async_stream(&flush/1, timeout: 4_000, on_timeout: :kill_task)
      |> Stream.each(fn
        {:ok, :ok} -> :ok
        _ -> Logger.warning("Owner stopped before its final workflow checkpoint was confirmed")
      end)
      |> Stream.run()
    end
  end

  defp flush(pid) do
    GenServer.call(pid, :checkpoint_owner_shutdown, 3_500)
  catch
    :exit, {:noproc, _} -> :ok
    :exit, reason -> {:error, reason}
  end
end
