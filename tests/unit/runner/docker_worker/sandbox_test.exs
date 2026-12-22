defmodule MirrorNeuron.Runner.DockerWorker.SandboxTest do
  use MirrorNeuron.DockerWorkerCase, async: false

  alias MirrorNeuron.Runner.DockerWorker.Sandbox

  test "a stopped sandbox starts and is checked before a run uses it", %{state: state} do
    config = prepared(state, "Stopped")
    assert {:ok, %{"name" => "owned-worker"}} = Sandbox.ensure("job", config)
    assert operations(state) == ~w(get start get exec)
  end

  test "a running shared sandbox is not started again", %{state: state} do
    config = prepared(state, "Ready")
    assert {:ok, _} = Sandbox.ensure("job", config)
    assert operations(state) == ~w(get exec)
  end

  test "a step without a prepared sandbox never runs" do
    for config <- [%{}, %{"docker_worker_container_name" => "old", "image" => "worker"}] do
      assert {:error, reason} = Sandbox.ensure("job", config)
      assert reason =~ "Refresh the job"
    end
  end

  test "a missing or failed sandbox is reported, not recreated", %{state: state} do
    assert {:error, reason} = Sandbox.ensure("job", prepared(state, nil))
    assert reason =~ "no longer exists"
    assert {:error, reason} = Sandbox.ensure("job", prepared(state, "Error"))
    assert reason =~ "failed"
    assert operations(state) == ~w(get get)
  end

  test "a failed start is reported before dispatch", %{state: state} do
    config = prepared(state, "Stopped")
    fail(state, %{"start" => "no space"})
    assert {:error, %{"exit_code" => 7, "logs" => "no space"}} = Sandbox.ensure("job", config)
  end

  @tag :tmp_dir
  test "storage that the worker cannot write stops the step", %{state: state, tmp_dir: tmp_dir} do
    missing = Path.join(tmp_dir, "missing")
    config = put_in(prepared(state, "Ready"), ["sandbox", "storage", "write"], [tmp_dir, missing])
    assert {:error, %{"logs" => reason}} = Sandbox.ensure("job", config)
    assert reason =~ "cannot write to #{missing}"
  end

  @tag :tmp_dir
  test "a macOS share opens a run's files and closes their parent", context do
    %{state: state, tmp_dir: tmp_dir} = context
    storage = Path.join(tmp_dir, "submissions/run")
    File.mkdir_p!(storage)
    private = Path.join(storage, "state.json")
    File.write!(private, "{}")
    File.chmod!(private, 0o600)

    stat = Path.join(tmp_dir, "bin/stat")
    File.mkdir_p!(Path.dirname(stat))
    File.write!(stat, "#!/bin/sh\necho 65735546\n")
    File.chmod!(stat, 0o755)
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", Path.dirname(stat) <> ":" <> path)

    config = put_in(prepared(state, "Ready"), ["sandbox", "storage"], %{"write" => [storage]})
    assert {:ok, _} = Sandbox.ensure("job", config)
    mode = &Bitwise.band(File.stat!(&1).mode, 0o777)
    assert mode.(Path.dirname(storage)) == 0o700
    assert mode.(private) == 0o606
  end

  test "a stopped gateway starts again, and only that container", %{state: state} do
    config = prepared(state, "Ready")
    File.touch!(Path.join(state, "gateway-down"))
    assert {:ok, _} = Sandbox.ensure("job", config)
    assert File.read!(Path.join(state, "podman")) == "start mirror-neuron-openshell\n"
  end

  test "pausing a job stops its sandbox once, and the next run starts it", %{state: state} do
    config = prepared(state, "Ready")
    assert :ok = MirrorNeuron.Runner.stop_prepared([config, config], :pause)
    assert operations(state) == ["stop"]
    assert {:ok, _} = Sandbox.ensure("job", config)
    assert operations(state) == ~w(stop get start get exec)
  end

  test "stopping accepts a removed sandbox and keeps other failures", %{state: state} do
    assert :ok = Sandbox.stop_prepared(prepared(state, nil))
    config = prepared(state, "Ready")
    fail(state, %{"stop" => "podman is unavailable"})
    assert {:error, %{"exit_code" => 7}} = Sandbox.stop_prepared(config)
  end

  test "saved OpenShell jobs explain how to continue" do
    assert {:error, reason} =
             MirrorNeuron.Runner.run(
               %{},
               %{"runner_module" => "MirrorNeuron.Runner.OpenShell"},
               job_id: "job"
             )

    assert reason =~ "Refresh the job"
  end

  test "a forward lasts as long as its owner keeps it open", %{state: state, root: root} do
    client = Path.join(root, "openshell")
    pid = Path.join(root, "pid")

    File.write!(
      client,
      "#!/bin/sh\necho $$ \"$@\" > '#{pid}.new'; mv '#{pid}.new' '#{pid}'\nexec sleep 300\n"
    )

    {:ok, sandbox} = Sandbox.stamp(prepared(state, "Ready"))

    forwards =
      Sandbox.forward(sandbox, [
        %{"label" => "web_ui", "port" => 61007, "protocol" => "http"},
        %{"label" => "media", "port" => 61008, "protocol" => "udp"}
      ])

    assert [_] = forwards
    [process, arguments] = pid |> eventually_read() |> String.split(" ", parts: 2)

    assert arguments ==
             "forward service owned-worker --target-port 61007 --local 0.0.0.0:61007\n"

    assert {_, 0} = System.cmd("kill", ["-0", process], stderr_to_stdout: true)
    Sandbox.close(forwards)
    assert Enum.any?(1..50, fn _ -> stopped?(process) end)
  end

  defp stopped?(process) do
    Process.sleep(20)
    {_, code} = System.cmd("kill", ["-0", process], stderr_to_stdout: true)
    code != 0
  end

  defp eventually_read(path) do
    Enum.find_value(1..100, fn _ ->
      Process.sleep(20)
      with {:error, _} <- File.read(path), do: nil, else: ({:ok, text} -> text)
    end)
  end
end
