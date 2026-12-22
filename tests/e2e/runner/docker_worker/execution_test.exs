defmodule MirrorNeuron.Runner.DockerWorkerTest.ExecutionTest do
  use MirrorNeuron.DockerWorkerCase, async: false

  alias MirrorNeuron.Runner.DockerWorker

  test "runs the command in the prepared sandbox and relays its events", %{state: state} do
    parent = self()

    script = """
    test "$EXAMPLE" = 1 && test -f "$MN_INPUT_FILE" && test "$PWD" = "$MN_WORKDIR" || exit 3
    echo '__MN_EVENT__{"type":"tool_call_completed","payload":{"category":"tool","message":"Browsed example.com","tool_name":"w3m","target":"https://example.com","status":"completed"}}'
    echo worker output
    """

    config =
      prepared(state, "Stopped", %{
        "command" => ["sh", "-c", script],
        "environment" => %{"EXAMPLE" => "1"}
      })

    assert {:ok, result} =
             DockerWorker.run(%{"hello" => "world"}, config,
               job_id: "job-1",
               agent_id: "worker",
               event_callback: &send(parent, {:docker_event, &1, &2})
             )

    assert result["runner"] == "docker_worker"
    assert result["container_name"] == "owned-worker"
    assert result["stdout"] =~ "worker output"
    refute result["stdout"] =~ "__MN_EVENT__"

    assert_receive {:docker_event, "docker_worker_command_started", %{"category" => "system"}}

    assert_receive {:docker_event, "tool_call_completed",
                    %{"tool_name" => "w3m", "agent_id" => "worker"}}

    assert_receive {:docker_event, "docker_worker_command_completed", %{"category" => "system"}}

    assert request(state)["environment"]["MN_EXECUTION_NODE"] == to_string(Node.self())
    # Nothing of the invocation stays in the sandbox.
    assert File.ls!(Path.join(state, "job/runs/worker")) == []
  end

  test "credentials reach the worker without appearing in any command line", %{state: state} do
    config =
      prepared(state, "Ready", %{
        "command" => [
          "sh",
          "-c",
          "test \"$API_KEY\" = private-value && ls -a \"$MN_BUNDLE_ROOT\""
        ],
        "environment" => %{"API_KEY" => "private-value"}
      })

    assert {:ok, result} = DockerWorker.run(%{}, config, job_id: "job", agent_id: "worker")
    refute result["stdout"] =~ ".mn-command.json"
    refute inspect(calls(state), limit: :infinity, printable_limit: :infinity) =~ "private-value"
  end

  test "a command larger than an OpenShell argument still runs", %{state: state} do
    text = String.duplicate("a", 60_000)
    config = prepared(state, "Ready", %{"command" => ["sh", "-c", "echo ${#1}", "size", text]})
    assert {:ok, result} = DockerWorker.run(%{}, config, job_id: "job", agent_id: "worker")
    assert result["stdout"] =~ "60000"
  end

  test "a failed command keeps its exit code and output", %{state: state} do
    config = prepared(state, "Ready", %{"command" => ["sh", "-c", "echo broken >&2; exit 37"]})

    assert {:error, %{"exit_code" => 37, "stdout" => "broken\n"}} =
             DockerWorker.run(%{}, config, job_id: "job", agent_id: "worker")
  end

  test "agents of a job share one sandbox with separate directories", %{state: state} do
    config = prepared(state, "Stopped", %{"command" => ["true"]})

    for agent <- ~w(agent-a agent-b),
        do: assert({:ok, _} = DockerWorker.run(%{}, config, job_id: "job", agent_id: agent))

    assert Enum.count(operations(state), &(&1 == "start")) == 1

    assert [parent_a, parent_b] =
             for(["sandbox", "upload", _, _, _, parent] <- calls(state), do: parent)

    assert parent_a != parent_b
    refute "delete" in operations(state)
  end

  test "an unprepared step or image never reaches OpenShell", %{state: state} do
    unprepared = %{"image" => "worker:latest", "command" => ["true"]}

    assert {:error, reason} =
             DockerWorker.run(%{}, unprepared, job_id: "job", agent_id: "worker")

    assert reason =~ "no prepared Docker worker sandbox"

    unbuilt = prepared(state, "Ready", %{"docker_worker_image" => "bundle/docker_worker"})
    assert {:error, reason} = DockerWorker.run(%{}, unbuilt, job_id: "job", agent_id: "worker")
    assert reason =~ "docker_worker image build is owned by mn-python-sdk/API/CLI"
    refute File.exists?(Path.join(state, "calls"))
  end

  test "live preparation and progress receipts survive the soft deadline", %{state: state} do
    script = """
    import json, time
    def preparation(kind):
        print('__MN_EVENT__'+json.dumps({"type":"runtime_preparation_"+kind,
          "payload":{"attempt_id":"actual-attempt","preparation_id":"model","kind":"model","timeout_ms":5000}}), flush=True)
    preparation('started')
    time.sleep(1.2)
    preparation('finished')
    for n in range(12):
        print('__MN_AGENT_BEACON__'+json.dumps({"source":"agent","pid":7,"progress_sequence":n}), flush=True)
        time.sleep(.1)
    print('finished')
    """

    message =
      MirrorNeuron.Message.new("progress-job", "source", "worker", "input", %{},
        headers: %{
          "mn.workflow.attempt_id" => "actual-attempt",
          "mn.workflow.step_id" => "logical-step"
        }
      )

    config =
      prepared(state, "Ready", %{
        "command" => ["python3", "-u", "-c", script],
        "timeout_seconds" => 0.5
      })

    assert {:ok, result} =
             DockerWorker.run(%{}, config,
               job_id: "progress-job",
               agent_id: "worker",
               message: message
             )

    assert result["stdout"] =~ "finished"
    refute result["stdout"] =~ "__MN_"
  end

  test "a timeout and a cancellation stop the whole process tree", %{state: state} do
    script = """
    import json, subprocess, sys, time
    child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(300)'])
    print('__MN_EVENT__' + json.dumps({'type': 'started', 'payload': {'pid': child.pid}}), flush=True)
    time.sleep(300)
    """

    for {job, timeout, expected} <- [
          {"slow", 1, "docker worker command timed out"},
          {"cancelled", 60, "docker worker command interrupted"}
        ] do
      parent = self()

      config =
        prepared(state, "Ready", %{
          "command" => ["python3", "-c", script],
          "timeout_seconds" => timeout
        })

      run =
        Task.async(fn ->
          DockerWorker.run(%{}, config,
            job_id: job,
            agent_id: "worker",
            event_callback: &send(parent, {job, &1, &2})
          )
        end)

      assert_receive {^job, "started", %{"pid" => pid}}, 5_000
      if job == "cancelled", do: assert(:ok = DockerWorker.stop_commands(job, :all))
      assert {:error, %{"error" => ^expected}} = Task.await(run, 15_000)
      # A killed child may still be a zombie in a container without an init.
      {status, code} = System.cmd("ps", ["-o", "stat=", "-p", to_string(pid)])
      assert code != 0 or String.starts_with?(status, "Z")
    end
  end
end
