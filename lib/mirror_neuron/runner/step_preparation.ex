defmodule MirrorNeuron.Runner.StepPreparation do
  @moduledoc """
  Asks the SDK for what a step was promised at launch but does not have yet.

  Launch only pins skill versions and names the step's worker. Before the first step
  that needs them, the SDK on this node publishes the Agent Skill files and builds the
  worker. Later steps find both ready. The step reports this as preparation, so it does
  not use up the step's own time limit.
  """
  alias MirrorNeuron.ModelServices.Commands
  alias MirrorNeuron.Runner.{ServiceLifecycle, WorkflowEnvironment}

  # The SDK's own limits for a build and for downloads are shorter.
  @timeout_ms 7_200_000

  def ensure(config, opts) do
    case needs(config) do
      needs when map_size(needs) == 0 -> :ok
      needs -> prepare(needs, config, opts)
    end
  end

  defp needs(config) do
    skills = if is_binary(config["mn_agent_skills_id"]), do: %{"agent_skills" => true}, else: %{}

    case config["sandbox"] do
      %{"deferred" => true, "name" => name} when is_binary(name) ->
        Map.put(skills, "container_name", name)

      _ ->
        skills
    end
  end

  defp prepare(needs, config, opts) do
    identity = ServiceLifecycle.new(config, opts).receipt

    command =
      Map.merge(needs, %{
        "kind" => "prepare_step",
        "scope" => %{
          "job_id" => identity["job_id"],
          "execution_id" => Keyword.get(opts, :job_id),
          "runtime_run_id" => identity["run_id"]
        },
        "attempt_id" => run_attempt(config, opts),
        "timeout_seconds" => config["timeout_seconds"]
      })

    announced = announce(identity, opts)

    result =
      case request(command, opts) do
        {:ok, %{"status" => "ready"}} -> :ok
        {:ok, _} -> {:error, "The SDK did not confirm this step's worker and skills."}
        {:error, reason} -> {:error, "Couldn't prepare this step: #{describe(reason)}"}
      end

    announced.(result)
    result
  end

  # The SDK can take minutes to build a worker, and a cancelled run must not wait for
  # that. The SDK finishes a build that nobody waits for: a later run uses it, or the
  # removal of its job removes it.
  defp request(command, opts) do
    %Task{ref: ref} =
      task = Task.async(fn -> Commands.job_response_command(command, @timeout_ms) end)

    owner = Keyword.get(opts, :docker_owner_monitor)

    receive do
      {^ref, reply} ->
        Process.demonitor(ref, [:flush])
        reply

      {:DOWN, ^owner, :process, _owner, _reason} when is_reference(owner) ->
        stop(task)

      :terminate_docker_command ->
        stop(task)
    end
  end

  defp stop(task) do
    Task.shutdown(task, :brutal_kill)
    {:error, "the step was stopped"}
  end

  # The run attempt, not the step attempt: Core releases skills when a run attempt ends.
  defp run_attempt(config, opts) do
    environment = Map.merge(config["environment"] || %{}, WorkflowEnvironment.from_options(opts))
    environment["MN_ATTEMPT_ID"]
  end

  defp announce(identity, opts) do
    base = %{
      "schema" => "mn.agent.activity.v1",
      "job_id" => Keyword.get(opts, :job_id),
      "agent_id" => identity["service_id"],
      "step_id" => identity["step_id"],
      "attempt_id" => identity["attempt_id"],
      "source" => "runtime",
      "kind" => "dependencies",
      "purpose" => "skill",
      "preparation_id" => identity["generation"],
      "timeout_ms" => @timeout_ms
    }

    emit(opts, "runtime_preparation_started", Map.put(base, "phase", "preparing"))

    fn result ->
      {status, phase} = if result == :ok, do: {"completed", "ready"}, else: {"failed", "failed"}

      emit(
        opts,
        "runtime_preparation_finished",
        Map.merge(base, %{"status" => status, "phase" => phase})
      )
    end
  end

  defp emit(opts, type, payload) do
    case Keyword.get(opts, :event_callback) do
      callback when is_function(callback, 2) -> callback.(type, payload)
      _ -> :ok
    end
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
