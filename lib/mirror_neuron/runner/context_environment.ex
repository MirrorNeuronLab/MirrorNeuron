defmodule MirrorNeuron.Runner.ContextEnvironment do
  @moduledoc false

  @keys ~w(MN_CONTEXT_ADDR MN_CONTEXT_AUTH_TOKEN MN_CONTEXT_OBSERVABILITY MN_CONTEXT_TOKEN_COUNTER_FACTORY)

  # A node-local Membrane endpoint must use that execution node's credential.
  # Submission environments may originate on another independently installed node.
  def bind(environment, runtime_environment \\ System.get_env()) do
    if Enum.any?(@keys, &Map.has_key?(environment, &1)) do
      if not configured?(runtime_environment) do
        raise ArgumentError,
              "execution node requires a configured Membrane endpoint and authentication"
      end

      local(environment, runtime_environment)
    else
      environment
    end
  end

  # A policy that opens Membrane is enough: the worker needs no other setting.
  def grant(environment, runtime_environment \\ System.get_env()) do
    if configured?(runtime_environment),
      do: local(environment, runtime_environment),
      else: bind(environment, runtime_environment)
  end

  defp configured?(runtime_environment) do
    Enum.all?(
      ~w(MN_CONTEXT_ADDR MN_CONTEXT_AUTH_TOKEN),
      &(runtime_environment[&1] not in [nil, ""])
    )
  end

  defp local(environment, runtime_environment),
    do: Map.merge(Map.drop(environment, @keys), Map.take(runtime_environment, @keys))
end
