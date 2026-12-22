defmodule MirrorNeuron.Runner.DockerLifecycleTest do
  @moduledoc """
  Runs against a sandbox that the SDK prepared. `MN_TEST_DOCKER_WORKER` names a
  JSON file with the configuration of its step.
  """
  use ExUnit.Case, async: false

  alias MirrorNeuron.Runner.DockerCommand
  alias MirrorNeuron.Runner.DockerWorker
  alias MirrorNeuron.Runner.DockerWorker.Sandbox

  @config System.get_env("MN_TEST_DOCKER_WORKER")
  @moduletag skip: is_nil(@config)

  setup_all do
    config = @config |> File.read!() |> Jason.decode!()
    {:ok, sandbox} = Sandbox.ensure("lifecycle", config)
    on_exit(fn -> :ok = Sandbox.stop_prepared(config) end)
    {:ok, config: config, sandbox: sandbox}
  end

  test "owner death reaps its process tree and leaves another run and the sandbox alive",
       context do
    {owner, job, pids} = start_command(context, "owner")
    {other_owner, other_job, other_pids} = start_command(context, "other")

    Process.exit(owner, :kill)
    assert :ok = DockerCommand.terminate_job(job)
    assert_processes_stopped(context, pids)
    assert processes_alive?(context, other_pids)

    Process.exit(other_owner, :kill)
    assert :ok = DockerCommand.terminate_job(other_job)
    assert_processes_stopped(context, other_pids)
    assert_sandbox_usable(context)
  end

  test "timeout reaps descendants without deleting the prepared sandbox", context do
    {owner, _job, pids} = start_command(context, "timeout", 1)

    assert_receive {:result, ^owner, {:error, %{"error" => "docker worker command timed out"}}},
                   10_000

    assert_processes_stopped(context, pids)
    assert_sandbox_usable(context)
  end

  test "job cleanup waits for in-flight commands to stop", context do
    {owner, job, pids} = start_command(context, "cancel")
    assert :ok = DockerCommand.terminate_job(job)

    assert_receive {:result, ^owner, {:error, %{"error" => "docker worker command interrupted"}}},
                   10_000

    assert_processes_stopped(context, pids)
    assert_sandbox_usable(context)
  end

  test "the policy holds and declared storage is shared with Core", context do
    [run | _] = context.sandbox["storage"]["write"]

    script = """
    import json, os, pathlib, socket, sys
    def closed(action):
        try:
            action()
        except OSError:
            return True
        return False
    def connect(host, port):
        socket.create_connection((host, port), 5).close()
    print(json.dumps({
        'uid': os.getuid(),
        'home': os.environ['HOME'],
        'system': closed(lambda: open('/etc/written', 'w')),
        'image_root': closed(lambda: open('/root/written', 'w')),
        'public_site': closed(lambda: connect('1.1.1.1', 443)),
        'redis': closed(lambda: connect('host.openshell.internal', 6379)),
        'token': os.environ['MN_GRPC_AUTH_TOKEN'] != '',
    }))
    pathlib.Path(sys.argv[1], 'from-worker').write_text(pathlib.Path(sys.argv[1], 'from-core').read_text())
    """

    File.mkdir_p!(Path.join(run, "private"))
    File.write!(Path.join(run, "from-core"), "shared")
    config = Map.put(context.config, "command", ["python3", "-c", script, run])
    System.put_env("MN_GRPC_AUTH_TOKEN", "test-credential")
    assert {:ok, result} = DockerWorker.run(%{}, config, job_id: "policy", agent_id: "policy")

    assert Jason.decode!(result["stdout"]) == %{
             "uid" => 1000,
             "home" => "/mn/job",
             "system" => true,
             "image_root" => true,
             "public_site" => true,
             "redis" => true,
             "token" => true
           }

    assert File.read!(Path.join(run, "from-worker")) == "shared"
    File.rm!(Path.join(run, "from-worker"))
  end

  test "a reserved port reaches a server in the sandbox while the command runs", context do
    script = """
    import http.server, os
    server = http.server.HTTPServer(('127.0.0.1', int(os.environ['MN_PORT_WEB_UI'])), http.server.SimpleHTTPRequestHandler)
    print('__MN_EVENT__{"type": "listening", "payload": {}}', flush=True)
    server.handle_request()
    """

    test = self()
    config = Map.put(context.config, "command", ["python3", "-c", script])

    run =
      Task.async(fn ->
        DockerWorker.run(%{}, config,
          job_id: "page",
          agent_id: "page",
          allocation: %{"ports" => [%{"label" => "web_ui", "port" => 61_049}]},
          event_callback: fn type, _ -> send(test, type) end
        )
      end)

    assert_receive "listening", 20_000
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", 61_049, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET / HTTP/1.0\r\n\r\n")
    assert {:ok, "HTTP/1.0 200" <> _} = :gen_tcp.recv(socket, 0, 10_000)
    assert {:ok, _} = Task.await(run, 20_000)
  end

  defp start_command(context, label, timeout \\ 60) do
    test = self()
    job = "docker-lifecycle-#{label}-#{System.unique_integer([:positive])}"

    script = """
    import json, os, subprocess, sys, time
    child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(300)'])
    print('__MN_EVENT__' + json.dumps({'type': 'test_process_started', 'payload': {'pids': [os.getpid(), child.pid]}}), flush=True)
    time.sleep(300)
    """

    owner =
      spawn(fn ->
        result =
          DockerWorker.run(
            %{},
            Map.merge(context.config, %{
              "command" => ["python3", "-c", script],
              "timeout_seconds" => timeout
            }),
            job_id: job,
            agent_id: label,
            event_callback: fn type, payload ->
              send(test, {:event, job, type, payload})
            end
          )

        send(test, {:result, self(), result})
      end)

    on_exit(fn ->
      if Process.alive?(owner), do: Process.exit(owner, :kill)
      DockerCommand.terminate_job(job)
    end)

    assert_receive {:event, ^job, "test_process_started", %{"pids" => pids}}, 10_000
    {owner, job, pids}
  end

  defp assert_processes_stopped(context, pids) do
    refute processes_alive?(context, pids)
  end

  defp processes_alive?(context, pids) do
    script = """
    import os, sys
    alive = []
    for pid in sys.argv[1:]:
        try:
            with open('/proc/' + pid + '/stat') as record:
                alive.append(record.read().split(') ')[1].split()[0] != 'Z')
        except FileNotFoundError:
            alive.append(False)
    sys.exit(0 if any(alive) else 1)
    """

    command = ["python3", "-c", script | Enum.map(pids, &to_string/1)]
    match?({:ok, _}, Sandbox.exec(context.sandbox, command))
  end

  defp assert_sandbox_usable(context) do
    assert {:ok, output} = Sandbox.exec(context.sandbox, ["python3", "-c", "print('resumed')"])
    assert output =~ "resumed"
  end
end
