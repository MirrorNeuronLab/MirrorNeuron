defmodule MirrorNeuron.Runner.Sandbox do
  @moduledoc """
  Runs Native and Wasm commands inside Anthropic sandbox-runtime.

  The SDK stamps each prepared node with settings rendered from its policy
  (`mn_sdk.sandbox`). This module binds those settings to one invocation. A node
  without them gets the strict default: its workspace, its job storage and Core.
  A command whose sandbox cannot be described or started does not run.
  """

  alias MirrorNeuron.Artifacts.SharedStorage
  alias MirrorNeuron.Cluster.Manager
  alias MirrorNeuron.Config
  alias MirrorNeuron.ResourceSpec

  @schema "mn.sandbox.srt/v1"
  @host_schema "mn.sandbox.host/v1"
  @item ~r/\A\$\{([a-z_]+(?::[A-Za-z0-9_.-]+)?)\}(\/.*)?\z/
  @launcher ["/usr/local/bin/node", "/opt/mn-sandbox/launcher.mjs"]

  # The rendering of an empty policy, in the form the SDK stamps.
  @default %{
    "schema" => @schema,
    "network" => %{
      "strictAllowlist" => true,
      "deniedDomains" => [],
      "allowedDomains" => ["${service:core}"]
    },
    "filesystem" => %{
      "denyRead" => ["${protected}"],
      "allowRead" => ["${workspace}", "${runtime}", "${storage}"],
      "allowWrite" => ["${workspace}", "${storage_write}"],
      "denyWrite" => []
    }
  }

  @typedoc "`:bridge` is the SDK's client for a host worker; `:trusted` is any other runtime command."
  @type isolation :: :trusted | :bridge | {:sandbox, map()}

  @doc """
  Selects how a node's command is isolated.

  The SDK's bridge to a worker on the host operating system is trusted code. It
  carries that worker's own settings, which the host applies.
  """
  def isolation(config, workspace) do
    case Map.get(config, "sandbox") do
      %{"schema" => @host_schema} ->
        {:ok, :bridge}

      _ ->
        with {:ok, template} <- template(config),
             do: {:ok, {:sandbox, spec(template, config, workspace)}}
    end
  end

  # Wasm guests reach every service through Core, over a private Unix socket.
  # The runtime chooses the host executable, so it is readable wherever it is.
  def wasm(workspace, executable, socket) do
    template = put_in(@default, ["network", "allowedDomains"], [])

    {:sandbox,
     %{
       spec(template, %{}, workspace)
       | unix_sockets: true,
         private: Enum.map(List.wrap(socket), &Path.dirname/1),
         executables: [executable]
     }}
  end

  @doc "Wraps a resolved command. The caller deletes the returned settings file."
  def wrap(command, isolation, _env) when isolation in [:trusted, :bridge],
    do: {:ok, command, nil}

  def wrap(command, {:sandbox, spec}, env) do
    file = spec.workspace <> ".sandbox.json"
    temporary = Path.join(spec.workspace, ".tmp")

    with {:ok, settings} <- settings(spec, Map.new(env)),
         :ok <- File.mkdir_p(temporary),
         launch = %{"settings" => settings, "listen" => spec.listen, "temporary" => temporary},
         :ok <- File.write(file, Jason.encode!(launch)),
         :ok <- File.chmod(file, 0o600) do
      {:ok, launcher() ++ ["--settings", file, "--" | command], file}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "could not prepare the sandbox: #{inspect(reason)}"}
    end
  end

  @doc false
  def expand(template, bindings) do
    {:ok,
     Map.new(["network", "filesystem"], fn section ->
       {section, Map.new(template[section], fn {key, value} -> {key, items(value, bindings)} end)}
     end)}
  catch
    {:unbound, name} -> {:error, "This node has no #{name} for the sandbox"}
  end

  @doc "Core's address by name. The sandbox sends names, not loopback, through its proxy."
  def core_target do
    {:ok, name} = :inet.gethostname()
    "#{name}:#{Config.integer("MN_GRPC_PORT", :grpc_port)}"
  end

  defp launcher, do: Application.get_env(:mirror_neuron, :sandbox_launcher, @launcher)

  defp template(%{"sandbox" => %{"schema" => @schema} = template}), do: {:ok, template}

  defp template(%{"sandbox" => _}),
    do: {:error, "The prepared sandbox settings are not supported"}

  defp template(%{"policy" => _}) do
    {:error, "This worker's policy was not prepared. Refresh the job from its blueprint."}
  end

  defp template(_config), do: {:ok, @default}

  defp spec(template, config, workspace) do
    environment = Map.get(config, "environment", %{})

    %{
      template: template,
      workspace: workspace,
      python: get_in(config, ["python_environment", "path"]),
      storage: storage(environment),
      listen: listen(config),
      unix_sockets: false,
      private: [],
      executables: []
    }
  end

  defp settings(spec, env) do
    bindings = %{
      "protected" => protected(),
      "workspace" => [spec.workspace | spec.private],
      "runtime" => spec.executables ++ runtime(spec.python, env),
      "storage" => Enum.map(spec.storage, &elem(&1, 0)),
      "storage_write" => for({path, true} <- spec.storage, do: path),
      "run" => for({path, _} <- spec.storage, submission?(path), do: path),
      "job" => for({path, _} <- spec.storage, not submission?(path), do: path)
    }

    bindings = bindings |> Map.merge(services()) |> Map.merge(microservices(spec.template))

    with {:ok, settings} <- expand(spec.template, bindings) do
      {:ok,
       settings
       |> put_in(["network", "allowAllUnixSockets"], spec.unix_sockets or spec.listen != [])
       # Core's own container cannot mount a fresh /proc.
       |> Map.put("enableWeakerNestedSandbox", true)}
    end
  end

  defp items(value, _bindings) when not is_list(value), do: value

  defp items(values, bindings) do
    values
    |> Enum.flat_map(fn value ->
      case Regex.run(@item, value) do
        nil ->
          if String.contains?(value, "${"), do: throw({:unbound, value}), else: [value]

        [_, name | suffix] ->
          case Map.fetch(bindings, name) do
            {:ok, bound} -> Enum.map(bound, &(String.trim_trailing(&1, "/") <> Enum.join(suffix)))
            :error -> throw({:unbound, name})
          end
      end
    end)
    |> Enum.uniq()
  end

  # Runtime state, credentials, home directories and other invocations.
  defp protected do
    [
      System.user_home(),
      Config.optional_string("MN_HOME", :home),
      "/opt/mirror_neuron",
      "/run/podman",
      "/run/secrets",
      "/home",
      "/root",
      "/Users",
      Config.string("MN_TEMP_DIR", :temp_dir),
      System.tmp_dir!()
    ]
    |> Enum.filter(&(is_binary(&1) and File.dir?(&1)))
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
  end

  # Prepared environments live below the protected runtime home. A node can only
  # name one environment in that cache, never the cache or another path.
  defp runtime(python, env) do
    home = Config.optional_string("MN_HOME", :home) || "/root/.mn"

    caches =
      [
        System.get_env("MN_BLUEPRINT_PYTHON_ENVS_DIR"),
        Path.join(home, "cache/blueprint-python-envs"),
        Path.join(home, "cache/npm")
      ]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    environments =
      [python, env["VIRTUAL_ENV"], env["MN_PYTHON_ENV"], env["MN_NPM_MODULES"]]
      |> Enum.filter(fn path ->
        is_binary(path) and Enum.any?(caches, &strictly_within?(path, &1)) and File.dir?(path)
      end)
      |> Enum.uniq()

    environments ++ sdk_program(environments, home)
  end

  # An environment's `bin/mn-sdk` links to the program that the installer placed
  # in the runtime home. Only that fixed file is granted, wherever a link leads.
  defp sdk_program([], _home), do: []

  defp sdk_program(_environments, home) do
    Enum.filter([Path.join(home, "venv/share/mn-sdk/worker/mn-sdk")], &File.regular?/1)
  end

  # The runtime sets these names after it reads a blueprint's environment. Check
  # their location too, so that a saved definition cannot widen the sandbox.
  defp storage(environment) do
    shared = SharedStorage.root()

    submission = environment["MN_JOB_SHARED_STORAGE_ROOT"]
    data = environment["MN_JOB_DATA_DIR"]
    data_root = Config.optional_string("MN_JOB_DATA_ROOT", :job_data_root)

    [
      {submission, Path.join(shared, "submissions"), true},
      {data, data_root, environment["MN_JOB_DATA_ACCESS"] == "read_write"}
    ]
    |> Enum.filter(fn {path, root, _} ->
      is_binary(path) and is_binary(root) and strictly_within?(path, root) and File.dir?(path)
    end)
    |> Enum.map(fn {path, _, writable} -> {Path.expand(path), writable} end)
  end

  defp submission?(path),
    do: strictly_within?(path, Path.join(SharedStorage.root(), "submissions"))

  defp strictly_within?(path, root) do
    path = Path.expand(path)
    root = Path.expand(root)
    Path.type(path) == :absolute and String.starts_with?(path, root <> "/")
  end

  # Only ports that Core allocated to this node, never ones its blueprint names.
  # A web page is published from the container's interface, like the listener of
  # a worker without a sandbox. Every other port stays on loopback.
  defp listen(config) do
    allocation = ResourceSpec.allocation_env(Map.get(config, "__mirror_neuron_allocation", %{}))
    web_ui = System.get_env("MN_BLUEPRINT_WEB_UI_BIND_HOST") || "127.0.0.1"

    for {"MN_PORT_" <> name, value} <- allocation,
        not String.ends_with?(name, "_HOST"),
        {port, ""} <- [Integer.parse(value)],
        uniq: true,
        do: %{"port" => port, "host" => if(name == "WEB_UI", do: web_ui, else: "127.0.0.1")}
  end

  defp services do
    core = core_target()

    %{
      "service:core" => [core | own_addresses(core)],
      "service:context" => context(),
      "service:models" => gateways()
    }
  end

  # The SDK starts each microservice under this name when it prepares the worker;
  # see `mn_sdk.microservices`.
  defp microservices(template) do
    for "${microservice:" <> rest <- template["network"]["allowedDomains"],
        name = String.trim_trailing(rest, "}"),
        target = "mirror-neuron-#{name}:8080",
        into: %{},
        do: {"microservice:#{name}", [target | own_addresses(target)]}
  end

  # sandbox-runtime refuses a name that leads back to this node unless the
  # address itself is also allowed.
  defp own_addresses(target) do
    [name, port] = String.split(target, ":")

    case :inet.getaddr(String.to_charlist(name), :inet) do
      {:ok, address} -> ["#{:inet.ntoa(address)}:#{port}"]
      _ -> []
    end
  end

  defp context do
    case System.get_env("MN_CONTEXT_ADDR") do
      value when value in [nil, ""] -> []
      value -> [value |> String.split("://") |> List.last() |> String.trim_trailing("/")]
    end
  end

  # A model can be served by any node of the cluster, through its gateway.
  defp gateways do
    port = System.get_env("MN_LITELLM_GATEWAY_PORT") || "4000"

    configured =
      for name <- ~w(MN_LITELLM_GATEWAY_INTERNAL_API_BASE MN_LITELLM_GATEWAY_HOST_API_BASE),
          %URI{host: host, port: port} when is_binary(host) <- [
            URI.parse(System.get_env(name) || "")
          ],
          do: "#{host}:#{port}"

    nodes =
      for %{litellm: %{"host" => host, "port" => port}} when host not in [nil, ""] <-
            Manager.nodes(),
          do: "#{host}:#{port}"

    ["mn-litellm-proxy:4000", "host.docker.internal:#{port}", "host.containers.internal:#{port}"]
    |> Enum.concat(configured)
    |> Enum.concat(nodes)
    |> Enum.uniq()
  end
end
