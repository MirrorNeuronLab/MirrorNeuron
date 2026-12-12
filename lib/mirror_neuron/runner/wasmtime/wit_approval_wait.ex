defmodule MirrorNeuron.Sandbox.WitApprovalWait do
  @moduledoc "Suspend a WIT approval on its durable interaction and wake on authority changes."
  alias MirrorNeuron.Runtime.Interactions

  def await(id, scope) do
    Registry.register(MirrorNeuron.Runtime.EventRegistry, :interactions, nil)

    try do
      wait(id, scope)
    after
      Registry.unregister(MirrorNeuron.Runtime.EventRegistry, :interactions)
    end
  end

  defp wait(id, scope) do
    with {:ok, record} <- Interactions.command(%{"op" => "get", "id" => id}),
         true <- record["scope"] == scope,
         {:ok, run} <- MirrorNeuron.inspect_job(scope["execution_id"]),
         true <- run["status"] not in ~w(failed cancelled completed stopped paused) do
      cond do
        record["state"] != "pending" ->
          {:ok, record}

        is_integer(record["expires_at"]) and
            record["expires_at"] <= System.system_time(:millisecond) ->
          {:error, :approval_expired}

        true ->
          receive do
            :interaction_changed -> wait(id, scope)
          after
            # A control fence check retires the continuation if the Run stops.
            # Human decisions themselves wake this process through the registry.
            2_000 -> wait(id, scope)
          end
      end
    else
      _ -> {:error, :approval_wait_unavailable}
    end
  end
end
