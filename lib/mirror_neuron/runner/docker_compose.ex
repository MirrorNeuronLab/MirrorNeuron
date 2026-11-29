defmodule MirrorNeuron.Runner.DockerCompose do
  @behaviour MirrorNeuron.Runner
  @moduledoc false

  alias MirrorNeuron.ModelServices
  alias MirrorNeuron.Runner.ServiceLifecycle

  alias Mirrorneuron.Cluster.V1.{
    CleanupDockerComposeRequest,
    DockerComposeStatusRequest,
    PrepareDockerComposeRequest
  }

  @poll_ms 5_000

  @impl true
  def stop_commands(_job_id, _agents), do: :ok

  @impl true
  def control_profile(_config), do: MirrorNeuron.Runner.ControlProfile.service()

  @impl true
  # Pausing stops the agents that feed the model. Keep its prepared project
  # and the matching GPU reservation until the run finishes or is retired.
  def prepared_key(%{"compose" => %{"model_service" => true}}, :pause), do: nil

  def prepared_key(config, _transition) do
    record = MirrorNeuron.SafeAccess.map_get(config, "mn_docker_compose")

    if is_map(record),
      do:
        {MirrorNeuron.SafeAccess.map_get(record, "node"),
         MirrorNeuron.SafeAccess.map_get(record, "project_name")}
  end

  # Docker Compose is created by the selected node's native SDK service, never
  # by Core's own runtime compose. The runner owns only its one project record
  # and keeps the service attempt alive while that project is healthy.
  @impl true
  def run(payload, config, opts \\ [])

  def run(_payload, config, opts) when is_map(config) do
    lifecycle = ServiceLifecycle.new(config, opts) |> ServiceLifecycle.publish("starting", "")

    with {:ok, project} <- project_record(config) do
      cleanup_marker = {__MODULE__, :cleanup_complete, make_ref()}

      try do
        {run_result, lifecycle} =
          case start_project(project, config, opts) do
            {:ok, prepared} ->
              :ok =
                emit(opts, "docker_compose_ready", %{"project_name" => prepared["project_name"]})

              await_project(prepared, opts, lifecycle)

            {:error, _reason} = error ->
              {error,
               ServiceLifecycle.publish(lifecycle, "failed", "native_compose_prepare_failed")}
          end

        cleanup_result = cleanup_project(project)
        Process.put(cleanup_marker, true)

        case {run_result, cleanup_result} do
          {result, {:ok, _cleanup}} ->
            result

          {{:ok, _result}, {:error, reason}} ->
            ServiceLifecycle.publish(lifecycle, "failed", "native_compose_cleanup_failed")
            {:error, reason}

          {{:error, run_reason}, {:error, cleanup_reason}} ->
            {:error, "#{inspect(run_reason)}; cleanup also failed: #{inspect(cleanup_reason)}"}
        end
      after
        # Preparation can create containers before its RPC fails. The persisted
        # project record owns them even when no successful prepare reply arrives.
        if Process.delete(cleanup_marker) != true do
          _ = cleanup_project(project)
        end
      end
    else
      {:error, _reason} = error ->
        ServiceLifecycle.publish(lifecycle, "failed", "native_compose_prepare_failed")
        error
    end
  end

  def run(_payload, _config, _opts), do: {:error, "DockerCompose config must be an object"}

  @doc false
  @impl true
  def stop_prepared(config) when is_map(config) do
    with {:ok, project} <- project_record(config),
         {:ok, _response} <- cleanup_project(project) do
      :ok
    end
  end

  def stop_prepared(_config), do: :ok

  def cleanup_prepared_project(config), do: stop_prepared(config)

  defp start_project(project, %{"compose" => %{"model_service" => true}} = config, opts) do
    if opts[:resuming_service] do
      # The resumed invocation is still fenced by the same Run reservation.
      # Compose up can replace even a healthy container and evict its weights.
      case project_status(project) do
        {:ok, %{"ready" => true}} -> {:ok, project}
        {:ok, _} -> prepare_project(config, opts)
        {:error, _} = error -> error
      end
    else
      prepare_project(config, opts)
    end
  end

  defp start_project(_project, config, opts), do: prepare_project(config, opts)

  defp prepare_project(config, opts) do
    with {:ok, record} <- project_record(config) do
      environment = Map.get(config, "environment", %{})

      request = %PrepareDockerComposeRequest{
        manifest_json:
          Jason.encode!(%{
            "metadata" => %{
              "mn_identity" => %{
                "job_id" => environment["MN_JOB_ID"] || Keyword.get(opts, :job_id, "")
              },
              "node_admission" => %{
                "run_id" => Keyword.get(opts, :job_id, ""),
                "reservation_generation" => config["node_admission_generation"]
              }
            },
            "agents" => %{
              "nodes" => [
                %{
                  "node_id" => Keyword.get(opts, :agent_id, "docker-compose"),
                  "config" => config
                }
              ]
            }
          }),
        submission_id: environment["MN_STORAGE_SUBMISSION_ID"] || record["project_name"],
        version: 1
      }

      with {:ok, response} <- ModelServices.prepare_docker_compose(request),
           {:ok, result} <- decode(response.result_json, "prepare"),
           [project | _] <- result["projects"] do
        {:ok, project}
      else
        [] -> {:error, "DockerCompose prepare returned no project"}
        {:error, _reason} = error -> error
        other -> {:error, "DockerCompose prepare returned invalid response: #{inspect(other)}"}
      end
    end
  end

  defp await_project(project, opts, lifecycle) do
    case project_status(project) do
      {:ok, %{"ready" => true}} ->
        lifecycle = ServiceLifecycle.publish(lifecycle, "serving", "")

        emit(opts, "docker_compose_health", %{
          "project_name" => project["project_name"],
          "status" => "healthy"
        })

        sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
        sleep.(@poll_ms)
        await_project(project, opts, lifecycle)

      {:ok, status} ->
        emit(opts, "docker_compose_health", %{
          "project_name" => project["project_name"],
          "status" => "failed",
          "details" => status
        })

        lifecycle = ServiceLifecycle.publish(lifecycle, "failed", "native_compose_unhealthy")
        {{:error, "DockerCompose project is not healthy"}, lifecycle}

      {:error, reason} ->
        emit(opts, "docker_compose_health", %{
          "project_name" => project["project_name"],
          "status" => "failed",
          "details" => to_string(reason)
        })

        lifecycle = ServiceLifecycle.publish(lifecycle, "failed", "native_compose_status_failed")
        {{:error, reason}, lifecycle}
    end
  end

  defp project_status(project) do
    request = %DockerComposeStatusRequest{project_json: Jason.encode!(project), version: 1}

    with {:ok, response} <- ModelServices.docker_compose_status(request),
         {:ok, result} <- decode(response.result_json, "status") do
      {:ok, result}
    end
  end

  defp cleanup_project(project) do
    request = %CleanupDockerComposeRequest{projects_json: [Jason.encode!(project)], version: 1}

    result =
      case Map.get(project, "node") do
        node_name when is_binary(node_name) and node_name != "" ->
          ModelServices.cleanup_docker_compose_on_node(node_name, request)

        _ ->
          ModelServices.cleanup_docker_compose(request)
      end

    with {:ok, response} <- result,
         {:ok, cleanup} <- decode(response.result_json, "cleanup"),
         [] <- Map.get(cleanup, "errors", []) do
      {:ok, cleanup}
    else
      errors when is_list(errors) -> {:error, "DockerCompose cleanup failed: #{inspect(errors)}"}
      {:error, _reason} = error -> error
      other -> {:error, "DockerCompose cleanup returned invalid response: #{inspect(other)}"}
    end
  rescue
    error -> {:error, "DockerCompose cleanup failed: #{Exception.message(error)}"}
  end

  defp project_record(config) do
    case Map.get(config, "mn_docker_compose") do
      %{"project_name" => project_name} = record
      when is_binary(project_name) and project_name != "" ->
        {:ok, record}

      _ ->
        {:error, "DockerCompose runner requires a native prepared project record"}
    end
  end

  defp decode(value, stage) do
    case Jason.decode(value) do
      {:ok, result} when is_map(result) ->
        {:ok, result}

      {:ok, _other} ->
        {:error, "DockerCompose #{stage} response is not an object"}

      {:error, reason} ->
        {:error, "DockerCompose #{stage} response is invalid JSON: #{Exception.message(reason)}"}
    end
  end

  defp emit(opts, event_type, payload) do
    case Keyword.get(opts, :event_callback) do
      callback when is_function(callback, 2) ->
        # `send/2` returns the sent message, while the runner lifecycle uses
        # `:ok` as the callback contract.  Event delivery is best-effort and
        # must never turn a healthy Compose startup into an executor result.
        _ = callback.(event_type, Map.put(payload, "runner", "docker_compose"))
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
