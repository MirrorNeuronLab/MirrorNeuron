defmodule MirrorNeuron.Runner.Native.Execution do
  @moduledoc """
  Monitors command owners and starts isolated host ports.

  Every caller states how its command is isolated using `:isolation`: a
  `MirrorNeuron.Runner.Sandbox` specification, or a name for runtime code.
  """

  alias MirrorNeuron.Runner.Native.Beacons
  alias MirrorNeuron.Runner.Native.Command
  alias MirrorNeuron.Config
  alias MirrorNeuron.Runner.CoreEnvironment
  alias MirrorNeuron.Runner.HostProcess
  alias MirrorNeuron.Runner.Native.Ownership
  alias MirrorNeuron.Runner.Native.Stream
  alias MirrorNeuron.Runner.Sandbox
  alias MirrorNeuron.Runner.WorkflowEnvironment

  def stream_command(command, env, workdir, config, opts) do
    run_command(command, env, workdir, config, opts, Keyword.get(opts, :message))
  end

  def run_command(command, env, workdir, config, opts, message) do
    with_command(env, workdir, config, opts, message, fn run -> run.(command, []) end)
  end

  # Runs `callback` in the process that owns the command. A callback can add
  # options, such as an isolation that names a socket it has just opened.
  def with_command(env, workdir, config, opts, message, callback) do
    owner = self()
    result_ref = make_ref()

    {runner, monitor_ref} =
      spawn_monitor(fn ->
        run = fn [command | args], extra ->
          opts = Keyword.merge(opts, extra)
          execute_command(owner, command, args, env, workdir, config, opts, message)
        end

        send(owner, {result_ref, callback.(run)})
      end)

    receive do
      {^result_ref, result} ->
        Process.demonitor(monitor_ref, [:flush])
        result

      {:DOWN, ^monitor_ref, :process, ^runner, _reason} ->
        {:error, "Native worker command stopped before returning a result"}
    end
  end

  defp execute_command(owner, command, args, env, workdir, config, opts, message) do
    case Command.resolve_executable(command, workdir, env) do
      nil ->
        {:error,
         "Native worker executable not found: #{command}. Verify the Core runtime image contains the interpreter or executable declared by the blueprint"}

      executable ->
        with {:ok, [wrapped | wrapped_args], settings} <-
               Sandbox.wrap([executable | args], isolation(opts), env) do
          try do
            execute_resolved_command(
              owner,
              command,
              wrapped,
              wrapped_args,
              env,
              workdir,
              config,
              opts,
              message
            )
          after
            if settings, do: File.rm(settings)
          end
        end
    end
  end

  defp execute_resolved_command(
         owner,
         command,
         executable,
         args,
         env,
         workdir,
         config,
         opts,
         message
       ) do
    {port_executable, port_args, process_group?} = HostProcess.isolate(executable, args)
    max_output_bytes = max_output_bytes(config)
    timeout_ms = timeout_ms(config)
    deadline = if timeout_ms, do: System.monotonic_time(:millisecond) + timeout_ms

    beacon_state =
      Beacons.beacon_state(config, opts, message)
      |> Map.put(:wit_ref, Keyword.get(opts, :wit_ref))
      |> Map.put(:bounded_output, Keyword.get(opts, :bounded_command_output, false))
      |> Map.put(:wire_bytes, 0)
      |> Map.put(
        :budget,
        MirrorNeuron.Runner.CommandBudget.new(
          timeout_ms,
          Map.merge(Map.get(config, "environment", %{}), Map.new(env))
          |> Map.merge(WorkflowEnvironment.from_options(opts)),
          Beacons.now_ms()
        )
      )

    owner_ref = Process.monitor(owner)
    job_id = Keyword.get(opts, :job_id)

    :ok = Ownership.register_host_process(job_id, Keyword.get(opts, :agent_id))

    port =
      Port.open(
        {:spawn_executable, String.to_charlist(port_executable)},
        [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:args, Enum.map(port_args, &String.to_charlist/1)},
          {:cd, String.to_charlist(workdir)},
          {:env,
           Enum.map(CoreEnvironment.host_process(env, isolation(opts)), fn {key, value} ->
             {String.to_charlist(key),
              if(is_nil(value), do: false, else: String.to_charlist(value))}
           end)}
        ]
      )

    beacon_state =
      if Keyword.get(opts, :wasm_guest, false) do
        {:os_pid, pid} = Port.info(port, :os_pid)
        Map.put(beacon_state, :wasm_pid, pid)
      else
        beacon_state
      end

    beacon_state = Beacons.emit_runtime_beacon(beacon_state, "started")

    Stream.collect_port_output(
      port,
      [],
      0,
      max_output_bytes,
      deadline,
      beacon_state,
      owner,
      owner_ref,
      process_group?,
      job_id
    )
  rescue
    error in ErlangError ->
      {:error, "failed to invoke #{command}: #{Exception.message(error)}"}
  end

  defp isolation(opts), do: Keyword.fetch!(opts, :isolation)

  defp timeout_ms(config) do
    case Map.get(config, "timeout_seconds") do
      value when is_integer(value) and value > 0 -> value * 1000
      value when is_float(value) and value > 0 -> trunc(value * 1000)
      _ -> nil
    end
  end

  defp max_output_bytes(config) do
    case Map.get(config, "max_output_bytes") do
      value when is_integer(value) and value > 0 -> value
      _ -> Config.integer("MN_MAX_ARTIFACT_BYTES", :max_artifact_bytes)
    end
  end
end
