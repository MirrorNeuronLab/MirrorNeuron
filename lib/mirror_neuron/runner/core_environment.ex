defmodule MirrorNeuron.Runner.CoreEnvironment do
  @moduledoc false

  # Credentials that control the runtime. Workers never receive them.
  @control_credentials ~w(MN_AUTH_TOKEN MN_GRPC_ADMIN_TOKEN MN_RUNTIME_CONTROL_TOKEN)
  @withheld @control_credentials ++ Enum.map(@control_credentials, &(&1 <> "_FILE"))

  # What a Native or Wasm command sees of Core's own environment. Everything
  # else there belongs to the runtime: Redis, cluster and service credentials.
  @inherited ~w(
    PATH LANG LC_ALL LC_CTYPE TZ SSL_CERT_FILE SSL_CERT_DIR
    MN_ENV MN_LOG_LEVEL MN_HOME MN_RUNS_ROOT MN_SHARED_STORAGE_ROOT MN_RUNTIME_SHARED_STORAGE_ROOT
    MN_JOB_DATA_ROOT MN_BLUEPRINT_PYTHON_ENVS_DIR MN_GRPC_AUTH_TOKEN MN_GRPC_PORT MN_GRPC_ADVERTISE_PORT
    MN_NETWORK_ADVERTISE_HOST MN_RUNTIME_MODEL_CONTROL_TARGET MN_DOCKER_NETWORK_MODE
    MN_LITELLM_GATEWAY_HOST MN_LITELLM_GATEWAY_PORT MN_LITELLM_GATEWAY_INTERNAL_API_BASE
    MN_LITELLM_GATEWAY_HOST_API_BASE
  )
  @inherited_prefixes ~w(MN_NODE_ MN_BLUEPRINT_WEB_UI_)
  # Never passed on, even when a blueprint asks for them using `pass_env`.
  @runtime_only ~w(MN_REDIS_ MN_CONTEXT_REDIS_URL MN_COOKIE MN_NETWORK_JOIN_TOKEN MN_SYNCTHING_)

  # A port extends Core's own environment, so each name that a command must not
  # see needs an explicit `nil`. That also removes a value from a saved definition.
  def host_process(environment, isolation, runtime_environment \\ System.get_env())

  def host_process(environment, :trusted, _runtime_environment),
    do: environment |> Map.new() |> Map.merge(Map.new(@withheld, &{&1, nil}))

  def host_process(environment, isolation, runtime_environment) do
    home = if isolation == :bridge, do: ["HOME"], else: []

    removed =
      for {name, _} <- runtime_environment,
          name not in @inherited and name not in home and
            not String.starts_with?(name, @inherited_prefixes),
          into: %{},
          do: {name, nil}

    removed
    |> Map.merge(Map.new(environment))
    |> Map.new(fn {name, value} ->
      {name, if(String.starts_with?(name, @runtime_only), do: nil, else: value)}
    end)
    |> Map.merge(Map.new(@withheld, &{&1, nil}))
  end

  # A sandbox inherits nothing from Core, so leaving a name out is enough.
  def sandbox_worker(environment), do: environment |> Map.new() |> Map.drop(@withheld)

  # A sandbox can't use the names of the runtime network. Its stamp has the
  # addresses that its policy opens. These belong to the node that runs it, and
  # so never come from a saved definition.
  def docker_worker(environment, services, auth_token) do
    [core | _] = services["core"] || raise ArgumentError, "The sandbox has no address for Core"

    environment
    |> Map.drop(@withheld)
    |> Map.reject(fn {name, _} -> String.starts_with?(name, @runtime_only) end)
    |> context(services["context"])
    |> models(services["models"])
    |> microservices(Map.drop(services, ~w(core context models)))
    |> Map.merge(%{
      "MN_GRPC_TARGET" => core,
      "MN_RUNTIME_MODEL_CONTROL_TARGET" => core,
      "MN_GRPC_AUTH_TOKEN" => to_string(auth_token || "")
    })
  end

  defp context(environment, [address | _]) when is_map_key(environment, "MN_CONTEXT_ADDR"),
    do: Map.put(environment, "MN_CONTEXT_ADDR", address)

  defp context(environment, _addresses),
    do: Map.drop(environment, ~w(MN_CONTEXT_ADDR MN_CONTEXT_AUTH_TOKEN))

  defp models(environment, [address | _]) do
    [host, port] = String.split(address, ":")

    Map.merge(environment, %{
      "MN_LITELLM_GATEWAY_HOST" => host,
      "MN_LITELLM_GATEWAY_PORT" => port,
      "MN_LITELLM_GATEWAY_INTERNAL_API_BASE" => "http://#{address}/v1",
      "MN_LITELLM_GATEWAY_HOST_API_BASE" => "http://#{address}/v1"
    })
  end

  defp models(environment, _addresses), do: environment

  defp microservices(environment, services) do
    for {name, [address | _]} <- services, into: environment do
      key = name |> String.upcase() |> String.replace("-", "_")
      {"MN_MICROSERVICE_#{key}_URL", "http://#{address}"}
    end
  end
end
