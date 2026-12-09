defmodule MirrorNeuron.Runner.CoreEnvironment do
  @moduledoc false

  # Credentials that control the runtime. Workers never receive them.
  @control_credentials ~w(MN_AUTH_TOKEN MN_GRPC_ADMIN_TOKEN MN_RUNTIME_CONTROL_TOKEN)
  @withheld @control_credentials ++ Enum.map(@control_credentials, &(&1 <> "_FILE"))

  # A port extends Core's own environment, so each name needs an explicit `nil`.
  # It removes an inherited value and one that a saved definition configured.
  def host_process(environment),
    do: environment |> Map.new() |> Map.merge(Map.new(@withheld, &{&1, nil}))

  # A sandbox inherits nothing from Core, so leaving a name out is enough.
  def sandbox_worker(environment), do: environment |> Map.new() |> Map.drop(@withheld)

  # These are execution-node values, never credentials from a saved definition.
  def docker_worker(environment, runtime_environment, auth_token) do
    port =
      present(runtime_environment["MN_GRPC_ADVERTISE_PORT"]) ||
        present(runtime_environment["MN_GRPC_PORT"]) || "55051"

    target =
      present(runtime_environment["MN_RUNTIME_MODEL_CONTROL_TARGET"]) ||
        "host.docker.internal:#{port}"

    environment
    |> Map.drop(@control_credentials)
    |> Map.merge(%{
      "MN_GRPC_TARGET" => target,
      "MN_RUNTIME_MODEL_CONTROL_TARGET" => target,
      "MN_GRPC_AUTH_TOKEN" => to_string(auth_token || "")
    })
  end

  defp present(nil), do: nil

  defp present(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end
end
