defmodule MirrorNeuron.Sandbox.DockerJobSandboxTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Sandbox.DockerJobSandbox

  setup do
    root =
      Path.join(System.tmp_dir!(), "mn-prepared-worker-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  test "starts the same stopped prepared container before returning it", %{root: root} do
    {config, calls} = docker(root, "exited")

    assert {:ok, %{"container_name" => "owned-worker"}} =
             DockerJobSandbox.ensure("job", "prepared:latest", config)

    assert File.read!(calls) ==
             "inspect --format {{.State.Status}} owned-worker\nstart owned-worker\n"
  end

  test "starts an existing created container without rebuilding it", %{root: root} do
    {config, calls} = docker(root, "created")
    assert {:ok, _} = DockerJobSandbox.ensure("job", "prepared:latest", config)
    assert File.read!(calls) =~ "start owned-worker\n"
    refute File.read!(calls) =~ "run "
  end

  test "leaves a running shared container undisturbed", %{root: root} do
    {config, calls} = docker(root, "running")
    assert {:ok, _} = DockerJobSandbox.ensure("job", "prepared:latest", config)
    assert File.read!(calls) == "inspect --format {{.State.Status}} owned-worker\n"
  end

  test "rejects a missing prepared container instead of recreating it", %{root: root} do
    {config, calls} = docker(root, "missing")

    assert {:error, %{"exit_code" => 1}} =
             DockerJobSandbox.ensure("job", "prepared:latest", config)

    assert File.read!(calls) == "inspect --format {{.State.Status}} owned-worker\n"
  end

  test "preserves explicit paused state", %{root: root} do
    {config, calls} = docker(root, "paused")
    assert {:error, reason} = DockerJobSandbox.ensure("job", "prepared:latest", config)
    assert reason =~ "paused"
    refute File.read!(calls) =~ "start "
  end

  test "reports a failed start before dispatch", %{root: root} do
    {config, _calls} = docker(root, "exited", 9)

    assert {:error, %{"exit_code" => 9, "logs" => "start failed\n"}} =
             DockerJobSandbox.ensure("job", "prepared:latest", config)
  end

  test "stops only the prepared worker and accepts confirmed prior removal", %{root: root} do
    {config, calls} = docker(root, "running")
    assert :ok = DockerJobSandbox.stop_prepared_container(config)
    assert File.read!(calls) == "stop --time 10 owned-worker\n"
    {config, _calls} = docker(root, "missing")
    assert :ok = DockerJobSandbox.stop_prepared_container(config)
  end

  test "pausing a job stops its worker, and the next invocation restarts it", %{root: root} do
    {config, calls} = docker(root, "exited")
    config = Map.put(config, "runner_module", "MirrorNeuron.Runner.DockerWorker")

    assert :ok = MirrorNeuron.Runner.stop_prepared([config, config], :pause)
    assert {:ok, _} = DockerJobSandbox.ensure("job", "prepared:latest", config)

    assert File.read!(calls) ==
             "stop --time 10 owned-worker\ninspect --format {{.State.Status}} owned-worker\nstart owned-worker\n"
  end

  test "retains cleanup failure when Docker cannot confirm worker removal", %{root: root} do
    {config, _calls} = docker(root, "unavailable")
    assert {:error, %{"exit_code" => 7}} = DockerJobSandbox.stop_prepared_container(config)
  end

  defp docker(root, state, start_code \\ 0) do
    executable = Path.join(root, "docker")
    calls = Path.join(root, "calls")

    File.write!(executable, """
    #!/bin/sh
    echo "$*" >> '#{calls}'
    case "$1" in
      inspect)
        if [ '#{state}' = missing ]; then echo 'No such container' >&2; exit 1; fi
        echo '#{state}'
        ;;
      start)
        if [ '#{start_code}' != 0 ]; then echo 'start failed' >&2; exit #{start_code}; fi
        echo owned-worker
        ;;
      stop)
        if [ '#{state}' = missing ]; then echo 'No such container' >&2; exit 1; fi
        if [ '#{state}' = unavailable ]; then echo 'Cannot connect to the Docker daemon' >&2; exit 7; fi
        echo owned-worker
        ;;
      *) exit 90 ;;
    esac
    """)

    File.chmod!(executable, 0o755)
    {%{"docker_bin" => executable, "docker_worker_container_name" => "owned-worker"}, calls}
  end
end
