defmodule MirrorNeuron.Sandbox.WitAgentSkills do
  @moduledoc """
  Route `mirror-neuron:run/agent-skills` calls to the invoking executor's native SDK.

  The SDK reads the Job's current skill lock and loaded set on every call, so a public
  skill added or unloaded after the Job was prepared takes effect on the next call. This
  module only checks the request shape and forwards the step's `agent_skills` selection.
  """
  alias MirrorNeuron.Artifacts.SharedStorage
  alias MirrorNeuron.ModelServices.Commands
  alias MirrorNeuron.Sandbox.{Wasmtime, WitModelWait}

  @limit 2_000_000

  def call(record, scope, operation, arguments, native) do
    with true <- valid?(operation, arguments),
         {:ok, arguments} <- decode(operation, arguments),
         selected when is_list(selected) and selected != [] <- native[:agent_skills] do
      command =
        %{
          "kind" => "wit_agent_skill",
          "scope" => scope,
          "run_data_ref" => SharedStorage.run_data_ref(record),
          "selected" => selected,
          "pip_declared" => pip_declared?(record),
          "operation" => operation,
          "arguments" => arguments,
          "timeout_seconds" => native[:timeout_seconds] || Wasmtime.max_compute_seconds()
        }
        |> WitModelWait.bind(native[:observation])

      observation = native[:observation]

      timeout =
        if observation, do: :infinity, else: :timer.seconds(Wasmtime.max_compute_seconds())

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
        {:ok, %{"value" => value}} when is_binary(value) -> {:ok, value}
        {:ok, %{"value" => value}} -> Jason.encode(value)
        _ -> {:error, :agent_skill_unavailable}
      end
    else
      _ -> {:error, :invalid_agent_skill_request}
    end
  end

  defp valid?("list", []), do: true

  defp valid?("read", [skill, path]),
    do: is_binary(skill) and is_binary(path) and byte_size(skill) <= 64 and byte_size(path) <= 512

  defp valid?("run", [skill, argv, options])
       when is_binary(skill) and is_list(argv) and is_binary(options) do
    byte_size(skill) <= 64 and byte_size(options) <= @limit and argv != [] and
      Enum.all?(argv, &is_binary/1) and
      Enum.reduce(argv, 0, &(byte_size(&1) + &2)) <= @limit
  end

  defp valid?(_, _), do: false

  defp decode("run", [skill, argv, ""]), do: {:ok, [skill, argv, %{}]}

  defp decode("run", [skill, argv, options]) do
    case Jason.decode(options) do
      {:ok, %{} = map} -> {:ok, [skill, argv, map]}
      _ -> :error
    end
  end

  defp decode(_, arguments), do: {:ok, arguments}

  defp pip_declared?(record) do
    manifest = record["manifest"] || %{}

    Enum.any?(
      (manifest["skill_dependencies"] || []) ++ (manifest["packages"] || []),
      &match?(%{"type" => "pip"}, &1)
    )
  end
end
