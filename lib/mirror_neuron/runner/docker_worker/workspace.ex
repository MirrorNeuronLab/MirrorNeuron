defmodule MirrorNeuron.Runner.DockerWorker.Workspace do
  @moduledoc "Runs a command in a prepared sandbox and cleans up the directory of its invocation."

  require Logger

  alias MirrorNeuron.Runner.DockerCommand
  alias MirrorNeuron.Runner.DockerWorker.{Context, Execution, Sandbox, Settings}
  alias MirrorNeuron.Runner.StepPreparation

  @root "/mn/job"

  @doc "The directory that `base_dir` becomes in the sandbox."
  def remote_dir(base_dir, opts), do: Path.join(parent(opts), Path.basename(base_dir))

  def run_worker_command(base_dir, config, opts) do
    remote_dir = remote_dir(base_dir, opts)
    workdir = workdir(config, remote_dir)

    with :ok <- StepPreparation.ensure(config, opts),
         {:ok, sandbox} <- Sandbox.ensure(Keyword.fetch!(opts, :job_id), config) do
      opts = Keyword.merge(opts, docker_sandbox: sandbox, docker_invocation_dir: remote_dir)
      environment = Context.runtime_env(workdir, remote_dir, sandbox, config, opts)

      DockerCommand.write_request(
        base_dir,
        config["command"] |> normalize_command() |> bootstrap(),
        workdir,
        environment
      )

      forwards = Sandbox.forward(sandbox, Context.allocation(config, opts)["ports"] || [])

      try do
        with :ok <- Sandbox.upload(sandbox, base_dir, parent(opts)),
             {:ok, output, exit_code} <-
               Execution.run(DockerCommand.wrap(remote_dir), sandbox, config, opts) do
          {:ok, output, exit_code, sandbox["name"]}
        end
      after
        Sandbox.close(forwards)
        stop_invocation(sandbox, remote_dir)

        if config |> Map.get("cleanup_remote_dir", true) |> Settings.truthy?(),
          do: Sandbox.exec(sandbox, ["rm", "-rf", remote_dir])
      end
    end
  end

  defp parent(opts),
    do: Path.join([@root, "runs", Settings.safe_name(Keyword.get(opts, :agent_id, "agent"))])

  defp workdir(config, remote_dir) do
    case Map.get(config, "workdir") || get_in(config, ["docker", "workdir"]) do
      @root <> "/" <> relative -> Path.join(remote_dir, relative)
      value when is_binary(value) and value not in ["", @root] -> value
      _ -> remote_dir
    end
  end

  defp normalize_command(nil), do: ["sh", "-lc", "echo 'No command configured for docker worker'"]
  defp normalize_command(command) when is_list(command), do: Enum.map(command, &to_string/1)
  defp normalize_command(command), do: ["sh", "-lc", to_string(command)]

  defp bootstrap(command) do
    [
      "sh",
      "-lc",
      """
      for root in "$MN_WORKDIR/.mn-local-skills" "$MN_BUNDLE_ROOT/.mn-local-skills" "/mn/job/.mn-local-skills"; do
        if [ -d "$root" ]; then
          for src in "$root"/*/src; do
            if [ -d "$src" ]; then
              PYTHONPATH="$src${PYTHONPATH:+:$PYTHONPATH}"
            fi
          done
        fi
      done
      export PYTHONPATH
      exec "$@"
      """,
      "mn-docker-worker-runtime"
    ] ++ command
  end

  defp stop_invocation(sandbox, remote_dir) do
    case DockerCommand.stop(sandbox, remote_dir) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("DockerWorker invocation cleanup failed; retrying: #{inspect(reason)}")
        Process.sleep(1_000)
        stop_invocation(sandbox, remote_dir)
    end
  end
end
