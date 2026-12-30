defmodule MirrorNeuron.Sandbox.WitAgentSkills do
  @moduledoc """
  Route `mirror-neuron:run/agent-skills` calls to the invoking executor's native SDK.

  The SDK reads the Job's current skill lock and enabled set on every call, so a public
  skill added or turned off after the Job was prepared takes effect on the next call. It
  loads a skill's files on first use, for the run attempt that Core names here. This
  module only checks the request shape and forwards the step's `agent_skills` selection.

  `mirror-neuron:run/agent-skill-control` calls take the same route. The SDK decides which
  catalog skills the Job's blueprint allows, and the run records what was loaded.
  """
  alias MirrorNeuron.Artifacts.SharedStorage
  alias MirrorNeuron.ModelServices.Commands
  alias MirrorNeuron.Sandbox.{Wasmtime, WitModelWait}

  @limit 2_000_000

  def call(record, scope, operation, arguments, native) do
    with true <- valid?(operation, arguments),
         {:ok, arguments} <- decode(operation, arguments),
         selected when is_list(selected) <- native[:agent_skills] || [],
         load? = native[:load_skills] == true,
         true <- load? or selected != [] do
      command =
        %{
          "kind" => "wit_agent_skill",
          "scope" => scope,
          "attempt_id" => record["attempt_id"],
          "run_data_ref" => SharedStorage.run_data_ref(record),
          "selected" => selected,
          "load_granted" => load?,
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
        # The interface returns JSON, so a file's text is a JSON string like any other value.
        {:ok, %{"value" => value}} -> Jason.encode(value)
        _ -> {:error, :agent_skill_unavailable}
      end
    else
      _ -> {:error, :invalid_agent_skill_request}
    end
  end

  @doc "Record a catalog skill that was just loaded or unloaded as an event of the run."
  def announce(runner, ref, "agent-skill-control." <> operation, {:ok, value} = reply) do
    case Jason.decode(value) do
      {:ok, %{"changed" => true, "name" => name, "commit" => commit}} ->
        send(runner, {:wit_model_status, ref, {:skill, operation, name, commit}})

      _ ->
        :ok
    end

    reply
  end

  def announce(_runner, _ref, _key, reply), do: reply

  defp valid?(operation, []) when operation in ["list", "available"], do: true

  defp valid?(operation, [skill]) when operation in ["load", "unload"],
    do: is_binary(skill) and byte_size(skill) <= 64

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
