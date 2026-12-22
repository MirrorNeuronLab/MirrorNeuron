defmodule MirrorNeuron.DockerWorkerCase do
  @moduledoc "Runs Docker workers against `fake_openshell.py`."
  use ExUnit.CaseTemplate

  using do
    quote do
      import MirrorNeuron.DockerWorkerCase
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "mn-docker-worker-#{System.unique_integer([:positive])}")
    state = Path.join(root, "state")
    openshell = Path.join(root, "openshell")
    podman = Path.join(root, "podman")
    File.mkdir_p!(state)
    File.cp!(Path.expand("fake_openshell.py", __DIR__), openshell)

    File.write!(podman, """
    #!/bin/sh
    echo "$*" >> '#{state}/podman'
    rm -f '#{state}/gateway-down'
    """)

    Enum.each([openshell, podman], &File.chmod!(&1, 0o755))

    settings = %{
      "MN_OPENSHELL_BIN" => openshell,
      "MN_OPENSHELL_CLIENT_DIR" => Path.join(root, "client"),
      "MN_DOCKER_BIN" => podman,
      "OPENSHELL_GATEWAY_ENDPOINT" => "http://inherited.invalid"
    }

    previous = Map.new(settings, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(settings)

    if is_nil(Process.whereis(MirrorNeuron.Runner.DockerProcessRegistry)) do
      start_supervised!(
        {Registry, keys: :duplicate, name: MirrorNeuron.Runner.DockerProcessRegistry}
      )
    end

    on_exit(fn ->
      System.put_env(previous)
      File.rm_rf(root)
    end)

    {:ok, root: root, state: state}
  end

  @doc "The configuration of a step whose sandbox exists in the given phase."
  def prepared(state, phase, config \\ %{}) do
    if phase, do: File.write!(Path.join(state, "phase-owned-worker"), phase)

    Map.merge(
      %{
        "runner_module" => "MirrorNeuron.Runner.DockerWorker",
        "image" => "worker:prepared",
        "sandbox" => %{
          "schema" => "mn.sandbox.openshell/v1",
          "name" => "owned-worker",
          "services" => %{"core" => ["host.openshell.internal:55051"]},
          "storage" => %{"write" => [], "read" => []}
        }
      },
      config
    )
  end

  def fail(state, failures), do: File.write!(Path.join(state, "fail"), Jason.encode!(failures))

  def calls(state) do
    state |> Path.join("calls") |> File.stream!() |> Enum.map(&Jason.decode!/1)
  end

  @doc "The operations sent to OpenShell, in order."
  def operations(state), do: Enum.map(calls(state), &Enum.at(&1, 1))

  @doc "What the last command was asked to run, before the sandbox removed the request."
  def request(state), do: state |> Path.join("request.json") |> File.read!() |> Jason.decode!()
end
