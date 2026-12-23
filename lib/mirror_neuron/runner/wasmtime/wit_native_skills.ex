defmodule MirrorNeuron.Sandbox.WitNativeSkills do
  @moduledoc "Route a selected, pinned WIT component import to the invoking executor's native SDK."
  alias MirrorNeuron.Artifacts.SharedStorage
  alias MirrorNeuron.ModelServices.Commands
  alias MirrorNeuron.Sandbox.{Wasmtime, WitModelWait}

  def call(
        record,
        scope,
        operation,
        input,
        %{skills: skills, executor: executor, access: access} = native
      ) do
    with [skill, method] <- String.split(operation, "."),
         %{} = dep <- declared(record, skills, skill),
         {:ok, service} <- service_binding(record, dep),
         {:ok, arguments} when is_map(arguments) <- Jason.decode(input) do
      command = %{
        "kind" =>
          if(dep["type"] == "microservice", do: "wit_skill_microservice", else: "wit_skill"),
        "scope" => scope,
        "run_data_ref" => SharedStorage.run_data_ref(record),
        "job_data_write" => record["job_data_access"] == "read_write" and access == "read_write",
        "skill" => skill,
        "operation" => method,
        "arguments" => arguments
      }

      observation = native[:observation]
      command = command |> Map.merge(service) |> WitModelWait.bind(observation)

      timeout =
        if observation, do: :infinity, else: :timer.seconds(Wasmtime.max_compute_seconds())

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
        {:ok, %{"value" => value}} ->
          Jason.encode(value)

        {:ok, %{"error" => "embedding_input_too_long"}}
        when operation == "workflow-context.query-knowledge" ->
          {:error, :embedding_input_too_long}

        {:ok, %{"error" => "embedding_model_unavailable"}}
        when operation == "workflow-context.query-knowledge" ->
          {:error, :embedding_model_unavailable}

        _ ->
          {:error, :native_skill_unavailable}
      end
    else
      _ -> {:error, :invalid_native_skill_request}
    end
  end

  defp service_binding(record, %{"type" => "microservice", "service" => key})
       when is_binary(key) do
    case get_in(record, ["manifest", "runtime", "models", key]) do
      model when is_map(model) -> {:ok, %{"service_model" => model}}
      _ -> :error
    end
  end

  defp service_binding(_, %{"type" => "wit"}), do: {:ok, %{}}
  defp service_binding(_, _), do: :error

  defp declared(record, selected, interface) do
    deps = get_in(record, ["manifest", "skill_dependencies"]) || []
    base = String.replace(interface, "-", "_")
    skill_name = base <> "_skill"
    package_name = "mn_sdk_" <> base

    Enum.find(deps, fn
      %{
        "name" => name,
        "source" => source,
        "type" => type,
        "version" => "1.0.0",
        "sha256" => digest
      }
      when is_binary(digest) ->
        ((type == "wit" and source in ["skill", "payload"]) or
           (type == "microservice" and source == "docker")) and name in selected and
          (name == skill_name or (source == "payload" and name == package_name)) and
          Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)

      _ ->
        false
    end)
  end
end
