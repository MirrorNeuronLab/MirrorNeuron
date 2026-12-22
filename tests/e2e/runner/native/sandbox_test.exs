defmodule MirrorNeuron.Runner.NativeTest.SandboxTest do
  @moduledoc "Runs commands through the real launcher, so it needs the Core image."
  use MirrorNeuron.NativeRunnerCase, async: false

  alias MirrorNeuron.Runner.Native

  @moduletag :sandbox

  setup do
    launcher = Application.get_env(:mirror_neuron, :sandbox_launcher)
    Application.delete_env(:mirror_neuron, :sandbox_launcher)

    on_exit(fn ->
      if launcher,
        do: Application.put_env(:mirror_neuron, :sandbox_launcher, launcher),
        else: Application.delete_env(:mirror_neuron, :sandbox_launcher)
    end)

    # Outside every path that the sandbox protects.
    root = "/srv/mn-sandbox-test-#{System.unique_integer([:positive])}"
    shared = Path.join(root, "shared")
    submission = Path.join(shared, "submissions/mine")
    data = Path.join(root, "job-data/mine")

    environment = %{
      "MN_RUNTIME_SHARED_STORAGE_ROOT" => shared,
      "MN_JOB_DATA_ROOT" => Path.join(root, "job-data"),
      "MN_REDIS_PASSWORD" => "private",
      "MN_UNLISTED_SECRET" => "private"
    }

    previous = Map.new(environment, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(environment)
    Enum.each([submission, data, Path.join(shared, "submissions/other")], &File.mkdir_p!/1)
    File.write!(Path.join(data, "history"), "earlier run")
    secret = Path.join(System.user_home!(), ".mn-sandbox-test-secret")
    File.write!(secret, "private")

    on_exit(fn ->
      Enum.each(previous, fn {name, value} -> restore_env(name, value) end)
      File.rm_rf!(root)
      File.rm!(secret)
    end)

    {:ok, root: root, submission: submission, data: data, secret: secret}
  end

  defp run(script, config \\ %{}, opts \\ []) do
    config = Map.merge(%{"command" => ["sh", "-c", script]}, config)

    case Native.run(%{}, config, Keyword.merge([job_id: "job", agent_id: "agent"], opts)) do
      {:ok, result} -> {0, result["stdout"]}
      {:error, %{"exit_code" => code} = result} -> {code, result["stdout"] <> result["stderr"]}
      {:error, reason} -> {:error, reason}
    end
  end

  test "a command keeps its workspace, output and exit status" do
    assert {0, "written"} = run("printf written > file && cat file")
    assert {7, _} = run("exit 7")
    assert {143, _} = run("kill -TERM $$")
    assert Path.wildcard(Path.join(System.tmp_dir!(), "*.sandbox.json")) == []
  end

  test "undeclared files stay out of reach",
       %{secret: secret, submission: submission} = context do
    other = Path.join(Path.dirname(submission), "other")
    assert {code, output} = run("cat #{secret}")
    assert code != 0 and not String.contains?(output, "private")

    for path <- ["/etc/x", "/usr/x", "/app/x", other <> "/x"],
        do: assert({code, _} = run("echo x > #{path}")) && assert(code != 0)

    refute File.exists?(Path.join(other, "x"))

    # A definition cannot name storage outside the runtime's own roots.
    forged = %{"environment" => %{"MN_JOB_SHARED_STORAGE_ROOT" => context.root}}
    assert {code, _} = run("echo x > #{context.root}/x", forged)
    assert code != 0
  end

  test "job storage follows its declared access", %{submission: submission, data: data} do
    environment = %{
      "MN_JOB_SHARED_STORAGE_ROOT" => submission,
      "MN_JOB_DATA_DIR" => data,
      "MN_JOB_DATA_ACCESS" => "read"
    }

    config = %{"environment" => environment}
    assert {0, "earlier run"} = run("cat #{data}/history; echo x > #{submission}/x", config)
    assert File.read!(Path.join(submission, "x")) == "x\n"
    assert {code, _} = run("echo x > #{data}/x", config)
    assert code != 0

    writable = put_in(config, ["environment", "MN_JOB_DATA_ACCESS"], "read_write")
    assert {0, _} = run("echo x > #{data}/x", writable)
  end

  test "an environment reaches the SDK program it links to, and no other file", %{root: root} do
    home = Path.join(root, "home")
    bin = Path.join(home, "cache/blueprint-python-envs/prepared/bin")
    program = Path.join(home, "venv/share/mn-sdk/worker/mn-sdk")
    private = Path.join(home, "runtime.env")
    Enum.each([bin, Path.dirname(program)], &File.mkdir_p!/1)
    File.write!(program, "#!/bin/sh\nprintf sdk\n")
    File.chmod!(program, 0o755)
    File.write!(private, "private")
    File.ln_s!("../../../../venv/share/mn-sdk/worker/mn-sdk", Path.join(bin, "mn-sdk"))
    File.ln_s!("../../../../runtime.env", Path.join(bin, "other"))

    previous = System.get_env("MN_HOME")
    System.put_env("MN_HOME", home)
    on_exit(fn -> restore_env("MN_HOME", previous) end)

    config = %{"environment" => %{"VIRTUAL_ENV" => Path.dirname(bin)}}
    assert {0, "sdk"} = run("#{bin}/mn-sdk", config)
    assert {code, output} = run("cat #{bin}/other", config)
    assert code != 0 and not String.contains?(output, "private")
    # A command without a prepared environment gets neither.
    assert {code, _} = run(program)
    assert code != 0
  end

  test "runtime credentials never reach a command, even when it asks" do
    config = %{"pass_env" => ["MN_REDIS_PASSWORD"]}
    assert {0, output} = run("env", config)
    refute output =~ "MN_REDIS_PASSWORD"
    refute output =~ "MN_UNLISTED_SECRET"
  end

  test "only granted addresses answer" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {0, 0, 0, 0}])
    {:ok, port} = :inet.port(listener)
    {:ok, name} = :inet.gethostname()

    server =
      spawn_link(fn ->
        Enum.each(Stream.cycle([1]), fn _ ->
          {:ok, peer} = :gen_tcp.accept(listener)
          # The sandbox first opens a connection only to check the address.
          _request = :gen_tcp.recv(peer, 0, 5_000)
          :gen_tcp.send(peer, "HTTP/1.0 200 OK\r\ncontent-length: 2\r\n\r\nok")
          :gen_tcp.close(peer)
        end)
      end)

    fetch =
      "curl -sS -m 5 http://#{name}:#{port}/ 2>&1; curl -sS -m 5 http://127.0.0.1:#{port}/ 2>&1"

    {_, output} = run(fetch)
    refute output =~ "ok\n" or String.ends_with?(output, "ok")

    # Core's own port is always granted, under Core's own name.
    previous = System.get_env("MN_GRPC_PORT")
    System.put_env("MN_GRPC_PORT", to_string(port))
    on_exit(fn -> restore_env("MN_GRPC_PORT", previous) end)
    assert {0, "ok"} = run("curl -sS -m 5 http://$MN_GRPC_TARGET/")
    Process.unlink(server)
    Process.exit(server, :kill)
  end

  test "Core's ports accept connections, and only the web page leaves loopback" do
    port = 20_000 + rem(System.unique_integer([:positive]), 9_000)
    ports = [%{"label" => "web_ui", "port" => port}, %{"label" => "tools", "port" => port + 1}]
    {:ok, interfaces} = :inet.getifaddrs()

    [address | _] =
      for {_, options} <- interfaces,
          {:addr, {first, _, _, _} = address} <- options,
          first != 127,
          do: :inet.ntoa(address)

    previous = System.get_env("MN_BLUEPRINT_WEB_UI_BIND_HOST")
    System.put_env("MN_BLUEPRINT_WEB_UI_BIND_HOST", "0.0.0.0")
    on_exit(fn -> restore_env("MN_BLUEPRINT_WEB_UI_BIND_HOST", previous) end)

    server =
      Task.async(fn ->
        serve = "python3 -m http.server --bind 127.0.0.1"

        run("#{serve} #{port} & exec #{serve} #{port + 1}", %{
          "__mirror_neuron_allocation" => %{"ports" => ports},
          "timeout_seconds" => 6
        })
      end)

    listed? = fn host, port ->
      {output, _} = System.cmd("curl", ["-s", "-m", "1", "http://#{host}:#{port}/"])
      output =~ "Directory listing"
    end

    assert wait_until(fn -> listed?.("127.0.0.1", port) and listed?.("127.0.0.1", port + 1) end)
    assert listed?.(address, port)
    refute listed?.(address, port + 1)
    Task.await(server, 10_000)
  end

  test "a cancelled command leaves no process" do
    marker = "987#{rem(System.unique_integer([:positive]), 10_000)}"
    task = Task.async(fn -> run("sleep #{marker} & sleep #{marker}", %{}, job_id: "cancel") end)
    running = fn -> elem(System.cmd("pgrep", ["-f", "sleep #{marker}"]), 1) == 0 end
    assert wait_until(running, 500)
    assert :ok = Native.terminate_job("cancel")
    assert {:error, _} = Task.await(task)
    assert wait_until(fn -> not running.() end)
  end

  test "a command does not start without its sandbox" do
    Application.put_env(:mirror_neuron, :sandbox_launcher, ["/usr/bin/false"])
    assert {1, ""} = run("echo started")
    Application.put_env(:mirror_neuron, :sandbox_launcher, ["/missing/launcher"])
    assert {1, output} = run("echo started")
    refute output =~ "started"

    assert {:error, message} = run("echo started", %{"policy" => %{}})
    assert message =~ "Refresh the job"
    assert {:error, _} = run("echo started", %{"sandbox" => %{"schema" => "mn.sandbox.srt/v2"}})
  end
end
