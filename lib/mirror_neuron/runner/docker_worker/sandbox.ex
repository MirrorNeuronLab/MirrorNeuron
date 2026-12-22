defmodule MirrorNeuron.Runner.DockerWorker.Sandbox do
  @moduledoc """
  The prepared OpenShell sandbox of a Docker worker.

  The SDK builds the image, creates a stopped sandbox that enforces the step's
  policy, and stamps its name on the node. Core starts that sandbox, runs
  commands in it, and stops it.
  """

  alias MirrorNeuron.Config

  @schema "mn.sandbox.openshell/v1"
  @gateway "mirror-neuron-openshell"
  @start_timeout_ms 60_000
  @gateway_timeout_ms 30_000
  # Fails with the reason if the image or a storage mount cannot hold a worker.
  @check """
  import os, sys
  try:
      import fcntl
      os.waitid
  except (ImportError, AttributeError):
      sys.exit('The Docker worker image needs Python 3 for Linux')
  for path in sys.argv[1:]:
      if not os.access(path, os.W_OK):
          sys.exit('The Docker worker cannot write to ' + path)
  """

  def stamp(%{"sandbox" => %{"schema" => @schema, "name" => name} = sandbox})
      when is_binary(name) and name != "",
      do: {:ok, sandbox}

  def stamp(_config) do
    {:error,
     "This step has no prepared Docker worker sandbox. Refresh the job from its blueprint."}
  end

  def name(config) do
    case stamp(config) do
      {:ok, sandbox} -> sandbox["name"]
      _ -> nil
    end
  end

  @doc "Start the prepared sandbox for a run and check that a worker can use it."
  def ensure(run_id, config) do
    with {:ok, sandbox} <- stamp(config),
         :ok <- bind_allocation(run_id, sandbox["name"], config),
         :ok <- start(sandbox["name"], deadline(@start_timeout_ms)),
         :ok <- grant_storage(sandbox["storage"] || %{}),
         {:ok, _} <- exec(sandbox, check_command(sandbox)) do
      {:ok, sandbox}
    end
  end

  @doc "Stop a sandbox. Its workspace stays until the SDK deletes it."
  def stop_prepared(config) do
    case stamp(config) do
      {:ok, sandbox} ->
        case call(["sandbox", "stop", sandbox["name"]]) do
          {:ok, _} -> :ok
          {:error, reason} -> if missing?(reason), do: :ok, else: {:error, reason}
        end

      _ ->
        :ok
    end
  end

  @doc "The phase of a sandbox, such as `Ready` or `Stopped`, or `:missing`."
  def phase(name) do
    with {:ok, output} <- call(["sandbox", "get", name, "--output", "json"]),
         {:ok, %{"phase" => phase}} <- Jason.decode(output) do
      {:ok, phase}
    else
      {:error, %{"logs" => _} = reason} ->
        if missing?(reason), do: {:ok, :missing}, else: {:error, reason}

      _ ->
        {:error, "OpenShell returned an invalid sandbox record"}
    end
  end

  def exec(sandbox, command), do: call(exec_arguments(sandbox, command))

  def exec_arguments(sandbox, command),
    do:
      ["sandbox", "exec", "--name", sandbox["name"], "--no-login-shell", "--no-tty", "--"] ++
        command

  @doc "Copy a directory into `parent` in the sandbox, under its own name."
  def upload(sandbox, directory, parent) do
    case call(["sandbox", "upload", "--no-git-ignore", sandbox["name"], directory, parent]) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Open each port that the scheduler reserved for this worker on Core, except UDP.

  A sandbox accepts no connections from outside. OpenShell carries them to its
  loopback interface, and the forward ends when the calling process does.
  """
  def forward(sandbox, ports) do
    for %{"port" => port} = request <- ports,
        is_integer(port),
        request["protocol"] != "udp" do
      {executable, arguments} =
        invocation([
          "forward",
          "service",
          sandbox["name"],
          "--target-port",
          to_string(port),
          "--local",
          "0.0.0.0:#{port}"
        ])

      # The shell ends the forward when this port closes its input.
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :stderr_to_stdout,
        env: port_environment(),
        args: [
          "-c",
          ~S("$@" </dev/null >/dev/null 2>&1 & child=$!; read -r _; kill "$child"),
          "forward",
          executable | arguments
        ]
      ])
    end
  end

  def close(forwards), do: Enum.each(forwards, &if(Port.info(&1), do: Port.close(&1)))

  @doc "The executable, arguments and environment of an OpenShell command."
  def command(arguments) do
    {executable, arguments} = invocation(arguments)
    # OpenShell would otherwise wait for input that nobody sends.
    {System.find_executable("sh"),
     ["-c", ~S(exec "$@" </dev/null), "openshell", executable | arguments], port_environment()}
  end

  defp invocation(arguments),
    do: {Config.string("MN_OPENSHELL_BIN", :openshell_bin), arguments}

  defp environment do
    client = Config.string("MN_OPENSHELL_CLIENT_DIR", :openshell_client_dir)

    [
      {"OPENSHELL_GATEWAY", "runtime"},
      {"OPENSHELL_GATEWAY_ENDPOINT", nil},
      {"XDG_CONFIG_HOME", client},
      {"XDG_STATE_HOME", Path.join(client, "state")},
      {"XDG_DATA_HOME", Path.join(client, "data")}
    ]
  end

  def port_environment do
    for {name, value} <- environment(),
        do: {String.to_charlist(name), if(value, do: String.to_charlist(value), else: false)}
  end

  # A node that restarted has a stopped gateway, which the first command starts.
  defp call(arguments, deadline \\ nil) do
    case run(arguments) do
      {:error, %{"logs" => logs}} = error ->
        cond do
          not String.contains?(logs, "transport error") ->
            error

          is_nil(deadline) ->
            _ = System.cmd(docker_bin(), ["start", @gateway], stderr_to_stdout: true)
            call(arguments, deadline(@gateway_timeout_ms))

          expired?(deadline) ->
            {:error, "The OpenShell gateway isn't running, so the Docker worker can't start."}

          true ->
            Process.sleep(500)
            call(arguments, deadline)
        end

      result ->
        result
    end
  rescue
    error in ErlangError -> {:error, "Couldn't run OpenShell: #{Exception.message(error)}"}
  end

  defp run(arguments) do
    {executable, arguments} = invocation(arguments)

    {output, code} =
      System.cmd(
        System.find_executable("sh"),
        ["-c", ~S(exec "$@" </dev/null), "openshell", executable | arguments],
        stderr_to_stdout: true,
        env: environment()
      )

    if code == 0,
      do: {:ok, output},
      else: {:error, %{"exit_code" => code, "logs" => String.trim(output)}}
  end

  defp start(name, deadline) do
    case phase(name) do
      {:ok, "Ready"} ->
        :ok

      {:ok, :missing} ->
        {:error,
         "The prepared Docker worker sandbox no longer exists. Refresh the job from its blueprint."}

      {:ok, "Error"} ->
        {:error, "The Docker worker sandbox failed. Refresh the job from its blueprint."}

      {:ok, phase} ->
        cond do
          expired?(deadline) ->
            {:error, "The Docker worker sandbox didn't start in time (#{phase})."}

          phase == "Stopped" ->
            with {:ok, _} <- call(["sandbox", "start", name]), do: start(name, deadline)

          true ->
            Process.sleep(200)
            start(name, deadline)
        end

      error ->
        error
    end
  end

  # The worker isn't root, so it can't use directories that Core or the node's
  # user owns. New files need an entry for root too, which is that user.
  #
  # Podman on macOS shares files through FUSE, which reports the user who asks as
  # the owner and keeps that answer for a moment. An access list or an owner's
  # mode then closes files at random. So everyone in the machine may use these
  # files, and the closed parent keeps the other accounts of the Mac out. The
  # supervisor of a command makes its new files the same way.
  @grant """
  cd "$2" || exit
  if [ "$(stat -f -c %t .)" = 65735546 ]; then
    chmod go-rwx .. && exec chmod -R "o+$1" .
  fi
  exec setfacl -R -P -m "u:1000:$1,d:u:1000:$1,d:u:0:rwX" .
  """

  defp grant_storage(storage) do
    for {access, paths} <- [{"rwX", storage["write"]}, {"rX", storage["read"]}],
        path <- paths || [],
        File.dir?(path) do
      System.cmd("sh", ["-c", @grant, "grant", access, path], stderr_to_stdout: true)
    end

    :ok
  end

  defp check_command(sandbox),
    do: ["python3", "-c", @check | get_in(sandbox, ["storage", "write"]) || []]

  defp bind_allocation(run_id, name, %{"resource_allocation" => %{"mode" => "shared"}} = config) do
    case MirrorNeuron.ModelServices.native_resource_command(%{
           "operation" => "bind_run_worker",
           "run_id" => run_id,
           "generation" => config["node_admission_generation"],
           "container_name" => name
         }) do
      {:ok, %{"status" => "bound"}} -> :ok
      _ -> {:error, "Couldn't bind the worker to its reserved resources."}
    end
  end

  defp bind_allocation(_run_id, _name, _config), do: :ok

  defp missing?(%{"logs" => logs}), do: String.contains?(logs, "sandbox not found")
  defp missing?(_reason), do: false

  defp docker_bin, do: Config.string("MN_DOCKER_BIN", :docker_bin)
  defp deadline(milliseconds), do: System.monotonic_time(:millisecond) + milliseconds
  defp expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline
end
