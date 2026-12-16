defmodule MirrorNeuron.Sandbox.WitPackages do
  @moduledoc """
  Route `mirror-neuron:run/packages` calls to the invoking executor's native SDK.

  The guest names a package and one of its exported functions. Core resolves that pair
  against the admitted manifest (`exports` on a pip or npm dependency) and the step's
  `package_exports` selection, so the executor only ever runs a target the blueprint
  declared. Python calls also carry every pinned pip requirement that exports functions,
  which the executor installs together into one environment.
  """
  alias MirrorNeuron.Artifacts.SharedStorage
  alias MirrorNeuron.ModelServices.Commands
  alias MirrorNeuron.Sandbox.{Wasmtime, WitModelWait}

  @limit 2_000_000

  def call(record, scope, [package, function, args], native)
      when is_binary(package) and is_binary(function) and is_binary(args) and
             byte_size(package) <= 214 and byte_size(function) <= 64 and
             byte_size(args) <= @limit do
    with true <- function in List.wrap((native[:package_exports] || %{})[package]),
         %{} = dependency <- declared(record, package),
         target when is_binary(target) <- get_in(dependency, ["exports", function]),
         {:ok, arguments} when is_map(arguments) <- decode(args) do
      command =
        %{
          "kind" => "wit_package_call",
          "scope" => scope,
          "run_data_ref" => SharedStorage.run_data_ref(record),
          "runtime" => if(dependency["type"] == "npm", do: "node", else: "python"),
          "package" => package,
          "target" => target,
          "pip_requirements" => pip_requirements(record),
          "arguments" => arguments,
          "timeout_seconds" => native[:timeout_seconds] || Wasmtime.max_compute_seconds()
        }
        |> WitModelWait.bind(native[:observation])

      forward(command, native)
    else
      _ -> {:error, :invalid_package_call}
    end
  end

  def call(_, _, _, _), do: {:error, :invalid_package_call}

  defp decode(""), do: {:ok, %{}}
  defp decode(args), do: Jason.decode(args)

  defp forward(command, native) do
    observation = native[:observation]
    timeout = if observation, do: :infinity, else: :timer.seconds(Wasmtime.max_compute_seconds())
    executor = native[:executor] || node()

    response =
      if executor == node(),
        do: Commands.job_response_command(command, timeout),
        else:
          :rpc.call(
            executor,
            Commands,
            :job_response_command,
            [command, timeout],
            if(observation, do: :infinity, else: timeout + 1_000)
          )

    case response do
      {:ok, %{"value" => value}} -> Jason.encode(value)
      _ -> {:error, :package_call_failed}
    end
  end

  defp dependencies(record) do
    manifest = record["manifest"] || %{}
    (manifest["skill_dependencies"] || []) ++ (manifest["packages"] || [])
  end

  defp declared(record, package) do
    Enum.find(dependencies(record), fn
      %{"type" => type, "name" => ^package, "exports" => %{}} when type in ["pip", "npm"] -> true
      _ -> false
    end)
  end

  defp pip_requirements(record) do
    for %{"type" => "pip", "name" => name, "version" => version, "exports" => %{}} <-
          dependencies(record),
        is_binary(name) and is_binary(version),
        uniq: true,
        do:
          if(String.starts_with?(version, "=="),
            do: name <> version,
            else: name <> "==" <> version
          )
  end
end
