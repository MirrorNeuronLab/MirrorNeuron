defmodule MirrorNeuron.Runtime.WorkflowAdmissionTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Manifest

  alias MirrorNeuron.{Manifest, Message}
  alias MirrorNeuron.Builtins.StepSource
  alias MirrorNeuron.Runtime.{WorkflowAdmission, WorkflowLedger, WorkflowMessage}

  test "a late coordinator reply defers the same delivery and preserves real owner errors" do
    message = Message.new("run", "producer", "consumer", "work", %{})

    owner =
      spawn(fn ->
        receive do
          {:"$gen_call", first, request} ->
            receive do
              {:"$gen_call", retry, ^request} ->
                GenServer.reply(first, {:ok, message})
                GenServer.reply(retry, {:ok, message})
            end
        end
      end)

    on_exit(fn -> Process.exit(owner, :kill) end)

    state = %{
      node: %{node_id: "consumer"},
      coordinator: owner,
      runtime_context: %{workflow_agent_steps: %{"consumer" => "step"}}
    }

    assert {:defer, :workflow_admission_pending} = WorkflowAdmission.prepare(message, state)
    assert {:ok, ^message} = WorkflowAdmission.prepare(message, state)
    assert {:error, {:workflow_admission_failed, _}} = WorkflowAdmission.prepare(message, state)
  end

  test "a generated source collects every upstream delivery in one ledger attempt" do
    {ledger, source, nodes} = generated_join()
    left = boundary("left")
    right = boundary("right")

    {{:defer, :workflow_dependencies_pending}, ledger, [_]} =
      WorkflowAdmission.admit(ledger, source.node_id, left)

    ledger = Enum.reduce(~w(left right), ledger, &complete(&2, &1))

    {{:ok, admitted_right}, ledger, [_]} =
      WorkflowAdmission.admit(ledger, source.node_id, right)

    {:ok, state} = StepSource.init(source)

    {:ok, state, [{:event, :step_source_waiting, _}]} =
      StepSource.handle_message(admitted_right, state, %{})

    # Reconnect/recovery must retain the source boundary's admission contract.
    ledger = Jason.decode!(Jason.encode!(ledger))

    {{:ok, admitted_left}, ledger, []} =
      WorkflowAdmission.admit(ledger, source.node_id, left)

    assert Message.id(admitted_left) == Message.id(left)

    for key <- ~w(attempt_id idempotency_key deadline_at) do
      assert Message.headers(admitted_left)["mn.workflow." <> key] ==
               Message.headers(admitted_right)["mn.workflow." <> key]
    end

    assert Message.headers(admitted_left)["mn.workflow.source_step_id"] == "left"
    assert Message.headers(admitted_right)["mn.workflow.source_step_id"] == "right"
    assert ledger["steps"]["publish"]["attempt_count"] == 1
    assert ledger["messages"][Message.id(left)]["status"] == "running"
    assert ledger["messages"][Message.id(right)]["status"] == "running"

    {:ok, state, actions} = StepSource.handle_message(admitted_left, state, %{})
    {:emit, "publish_started", output, _} = Enum.find(actions, &match?({:emit, _, _, _}, &1))
    assert output["outputs"] == %{"left" => "left result", "right" => "right result"}

    {{:ok, replay}, _, []} = WorkflowAdmission.admit(ledger, source.node_id, right)
    assert Message.headers(replay) == Message.headers(admitted_right)

    assert {:ok, _, [{:event, :step_source_duplicate_ignored, _}]} =
             StepSource.handle_message(replay, state, %{})

    attempt = Message.headers(admitted_left)["mn.workflow.attempt_id"]
    origin = WorkflowMessage.effect_origin(admitted_left)

    assert {:ok, ledger} =
             WorkflowAdmission.record_dispatch(ledger, source.node_id, "publish", attempt, origin)

    assert {:ok, ^ledger} =
             WorkflowAdmission.record_dispatch(ledger, source.node_id, "publish", attempt, origin)

    assert {:error, :stale_source_dispatch} =
             WorkflowAdmission.record_dispatch(
               ledger,
               source.node_id,
               "publish",
               "old-attempt",
               origin
             )

    assert {:error, :conflicting_source_dispatch} =
             WorkflowAdmission.record_dispatch(
               ledger,
               source.node_id,
               "publish",
               attempt,
               WorkflowMessage.effect_origin(admitted_right)
             )

    saved =
      ledger
      |> put_in(["steps", "left", "output"], %{"outputs" => %{"value" => "left result"}})
      |> put_in(["steps", "right", "output"], %{"outputs" => %{"value" => "right result"}})

    assert {:ok, restored} =
             MirrorNeuron.Runtime.WorkflowRetry.restore(
               saved,
               MirrorNeuron.Runtime.timestamp(),
               nodes
             )

    {restored, _, [{:redeliver, "publish", "publish__start", retry}]} =
      WorkflowLedger.reconcile(restored)

    {{:ok, retry}, _, _} = WorkflowAdmission.admit(restored, source.node_id, retry)

    assert Message.headers(retry)["mn.workflow.idempotency_key"] ==
             Message.headers(admitted_right)["mn.workflow.idempotency_key"]

    {:ok, fresh} = StepSource.init(source)
    assert {:ok, _, restored_actions} = StepSource.handle_message(retry, fresh, %{})

    assert {:emit, "publish_started", restored_output, _} =
             Enum.find(restored_actions, &match?({:emit, _, _, _}, &1))

    assert restored_output["outputs"] == output["outputs"]

    worker_message = fn input ->
      sender = %{job_id: "run", node: source, runtime_context: %{}}

      WorkflowMessage.build(sender, input, "publisher", "publish_started", %{},
        delivery_key: "1:publish_edge"
      )
    end

    original = worker_message.(admitted_left)
    redelivered = worker_message.(retry)
    refute Message.id(redelivered) == Message.id(original)

    refute WorkflowMessage.invocation_key(original) ==
             WorkflowMessage.invocation_key(worker_message.(admitted_right))

    assert WorkflowMessage.invocation_key(redelivered) == WorkflowMessage.invocation_key(original)
  end

  test "a returning parent cannot open a partial join before or after its ledger trigger is queued" do
    {ledger, source, nodes} = generated_join()
    left = boundary("left")
    right = boundary("right")

    {ledger, _, []} =
      WorkflowLedger.on_agent_event(
        ledger,
        "left",
        :workflow_step_attempt_completed,
        Message.body(left)
      )

    {{:defer, :workflow_dependencies_pending}, saved, [_]} =
      WorkflowAdmission.admit(ledger, source.node_id, left)

    {:ok, returning} =
      MirrorNeuron.Runtime.WorkflowRetry.restore(saved, MirrorNeuron.Runtime.timestamp(), nodes)

    assert {:skip, returning, [_]} = WorkflowAdmission.admit(returning, source.node_id, right)
    right_entry = Message.new("job", "runtime", "right", "init", %{})
    {{:ok, _}, returning, [_]} = WorkflowAdmission.admit(returning, "right", right_entry)

    {queued, _, [{:redeliver, "publish", "publish__start", trigger}]} =
      WorkflowLedger.on_agent_event(
        returning,
        "right",
        :workflow_step_attempt_completed,
        Message.body(right)
      )

    assert {:skip, queued, [_]} = WorkflowAdmission.admit(queued, source.node_id, right)
    assert queued["steps"]["publish"]["attempt_count"] == 0

    assert {{:ok, trigger}, active, [_]} =
             WorkflowAdmission.admit(queued, source.node_id, trigger)

    assert active["steps"]["publish"]["attempt_count"] == 1

    {:ok, fresh} = StepSource.init(source)

    assert {:ok, _, [{:event, :step_source_dispatched, _}, {:emit, _, joined, _}]} =
             StepSource.handle_message(trigger, fresh, %{})

    assert joined["outputs"] == %{"left" => "left result", "right" => "right result"}
  end

  test "a direct stream or collector admits distinct deliveries only at its declared entry" do
    for {kind, config} <- [{"generic", %{"workflow_complete_step" => false}}, {"stream", %{}}] do
      definition = %Manifest{
        flow: %{
          "steps" => [
            %{"id" => "consume", "run" => "consumer", "agent_ids" => ["consumer", "internal"]}
          ],
          "graph" => %{"edges" => []}
        }
      }

      nodes = [
        %{node_id: "consumer", agent_type: "executor", type: kind, config: config},
        %{node_id: "internal", agent_type: "executor", config: %{}}
      ]

      {ledger, []} = WorkflowLedger.new(definition, nodes) |> WorkflowLedger.job_running()
      first = Message.new("job", "producer", "consumer", "item", %{"index" => 1})
      second = Message.new("job", "producer", "consumer", "item", %{"index" => 2})
      {{:ok, admitted_first}, ledger, [_]} = WorkflowAdmission.admit(ledger, "consumer", first)
      ledger = Jason.decode!(Jason.encode!(ledger))
      {{:ok, admitted_second}, ledger, []} = WorkflowAdmission.admit(ledger, "consumer", second)
      assert Message.id(admitted_first) != Message.id(admitted_second)
      assert Message.headers(admitted_first) == Message.headers(admitted_second)
      assert ledger["steps"]["consume"]["attempt_count"] == 1
      assert ledger["messages"][Message.id(second)]["status"] == "running"
      foreign = Message.new("job", "producer", "internal", "item", %{})

      assert {{:error, :missing_workflow_attempt_context}, _, _} =
               WorkflowAdmission.admit(ledger, "internal", foreign)
    end
  end

  test "child planner admission uses its instance rather than the absent template step" do
    definition = %Manifest{
      flow: %{
        "steps" => [
          %{"id" => "inspect", "run" => "inspect"},
          %{"id" => "report", "run" => "report"}
        ],
        "graph" => %{"edges" => [%{"from" => "inspect", "to" => "report"}]},
        "child_workflows" => %{
          "inspect" => %{
            "planner" => "planner",
            "templates" => %{"planner" => %{"run" => "planner"}},
            "inputs" => %{"context" => ["outputs", "context"]},
            "outputs" => %{"result" => []},
            "max_rounds" => 2,
            "max_steps_per_round" => 2
          }
        }
      }
    }

    nodes = Enum.map(~w(inspect planner report), &%{node_id: &1, config: %{}})
    {ledger, []} = WorkflowLedger.new(definition, nodes) |> WorkflowLedger.job_running()
    input = Message.new("job", "runtime", "inspect", "start", %{})
    {{:ok, _}, ledger, [_]} = WorkflowAdmission.admit(ledger, "inspect", input)

    {ledger, _, [{:redeliver, "inspect:p0", "planner", message}]} =
      WorkflowLedger.on_agent_event(ledger, "inspect", :workflow_step_attempt_completed, %{
        "outputs" => %{"context" => %{}}
      })

    preliminary =
      Message.new("job", "inspect", "report", "done", %{"outputs" => %{"context" => %{}}})

    assert {:skip, ^ledger, []} = WorkflowAdmission.admit(ledger, "report", preliminary)

    refute Map.has_key?(ledger["steps"], "planner")
    {{:ok, admitted}, ledger, [_]} = WorkflowAdmission.admit(ledger, "planner", message)
    assert Message.headers(admitted)["mn.workflow.step_id"] == "inspect:p0"
    assert Message.headers(admitted)["mn.workflow.template_id"] == "planner"
    assert Message.headers(admitted)["mn.workflow.attempt_id"] == "inspect:p0:attempt:1"
    assert is_binary(Message.headers(admitted)["mn.workflow.idempotency_key"])

    {{:ok, replay}, _, []} = WorkflowAdmission.admit(ledger, "planner", message)
    assert Message.headers(replay) == Message.headers(admitted)

    {ledger, _, [{:redeliver, "report", "report", final_message}]} =
      WorkflowLedger.on_agent_event(ledger, "planner", :workflow_step_attempt_completed, %{
        "step_id" => "inspect:p0",
        "outputs" => %{
          "child_plan" => %{
            "decision" => "stop",
            "revision" => 0,
            "reason" => "Complete",
            "output" => %{"answer" => "Final child result"}
          }
        }
      })

    assert {:skip, ^ledger, []} = WorkflowAdmission.admit(ledger, "report", preliminary)
    assert {{:ok, _}, _, [_]} = WorkflowAdmission.admit(ledger, "report", final_message)
    assert Message.from(final_message) == "workflow_ledger"
    [parent] = Message.body(final_message)["parents"]
    assert parent["output"]["outputs"]["result"] == %{"answer" => "Final child result"}
  end

  test "a single-delivery fan-in ignores later declared upstream triggers without borrowing context" do
    definition = %Manifest{
      flow: %{
        "steps" => Enum.map(~w(left right publish), &%{"id" => &1, "run" => &1}),
        "graph" => %{"edges" => Enum.map(~w(left right), &%{"from" => &1, "to" => "publish"})}
      }
    }

    nodes = Enum.map(~w(left right publish), &%{node_id: &1, config: %{}})
    {ledger, []} = WorkflowLedger.new(definition, nodes) |> WorkflowLedger.job_running()
    ledger = Enum.reduce(~w(left right), ledger, &complete(&2, &1))

    left =
      Message.new("job", "left", "publish", "done", %{},
        headers: %{"mn.workflow.source_step_id" => "left"}
      )

    right =
      Message.new("job", "right", "publish", "done", %{},
        headers: %{"mn.workflow.source_step_id" => "right"}
      )

    {{:ok, _}, ledger, [_]} = WorkflowAdmission.admit(ledger, "publish", left)
    attempt = ledger["steps"]["publish"]["current_attempt"]
    {:skip, ledger, [_]} = WorkflowAdmission.admit(ledger, "publish", right)
    assert ledger["messages"][Message.id(right)]["status"] == "ignored"
    assert ledger["steps"]["publish"]["current_attempt"] == attempt

    foreign =
      Message.new("job", "external", "publish", "done", %{},
        headers: %{"mn.workflow.source_step_id" => "external"}
      )

    assert {{:error, :missing_workflow_attempt_context}, _, _} =
             WorkflowAdmission.admit(ledger, "publish", foreign)
  end

  @tag :blueprint_runtime
  test "a handled failure admits one fallback when its output races the ledger trigger" do
    definition = %Manifest{
      flow: %{
        "steps" => [
          %{
            "id" => "primary",
            "run" => "primary",
            "control" => %{
              "failure_policy" => "continue_partial",
              "retry" => %{"max_attempts" => 1}
            }
          },
          %{"id" => "fallback", "run" => "fallback", "trigger_rule" => "one_failed"}
        ],
        "graph" => %{
          "edges" => [%{"from" => "primary", "to" => "fallback", "accepts" => ["failed"]}]
        }
      }
    }

    nodes = Enum.map(~w(primary fallback), &%{node_id: &1, config: %{}})
    {ledger, []} = WorkflowLedger.new(definition, nodes) |> WorkflowLedger.job_running()
    input = Message.new("job", "runtime", "primary", "start", %{})
    {{:ok, _}, ledger, [_]} = WorkflowAdmission.admit(ledger, "primary", input)

    {ledger, _, [{:redeliver, "fallback", "fallback", trigger}]} =
      WorkflowLedger.on_agent_failed(ledger, "primary", "intentional outage")

    output =
      Message.new("job", "primary", "fallback", "primary_done", %{},
        headers: %{"mn.workflow.source_step_id" => "primary"}
      )

    for [first, second] <- [[output, trigger], [trigger, output]] do
      {{:ok, admitted}, started, [_]} = WorkflowAdmission.admit(ledger, "fallback", first)
      attempt = started["steps"]["fallback"]["current_attempt"]
      restored = started |> Jason.encode!() |> Jason.decode!()
      assert {:skip, skipped, [ignored]} = WorkflowAdmission.admit(restored, "fallback", second)
      assert ignored.type == :workflow_step_duplicate_message_ignored
      assert skipped["messages"][Message.id(second)]["status"] == "ignored"
      assert skipped["steps"]["fallback"]["current_attempt"] == attempt
      assert skipped["steps"]["fallback"]["attempt_count"] == 1
      assert {{:ok, replay}, _, []} = WorkflowAdmission.admit(skipped, "fallback", first)
      assert Message.headers(replay) == Message.headers(admitted)

      foreign = Message.new("job", "workflow_ledger", "fallback", "unrelated", %{})

      assert {{:error, :missing_workflow_attempt_context}, _, _} =
               WorkflowAdmission.admit(skipped, "fallback", foreign)
    end
  end

  defp generated_join do
    definition = %Manifest{
      flow: %{
        "steps" => [
          %{"id" => "left", "run" => "left"},
          %{"id" => "right", "run" => "right"},
          %{"id" => "publish", "run" => "publish__start"}
        ],
        "graph" => %{
          "edges" => [
            %{"from" => "left", "to" => "publish"},
            %{"from" => "right", "to" => "publish"}
          ]
        }
      }
    }

    source = %{
      node_id: "publish__start",
      agent_type: "step_source",
      config: %{
        "step_id" => "publish",
        "required_upstreams" => ["left", "right"],
        "fields" => %{
          "left" => %{"$ref" => "upstream", "step_id" => "left", "path" => ["value"]},
          "right" => %{"$ref" => "upstream", "step_id" => "right", "path" => ["value"]}
        },
        "output_message_type" => "publish_started"
      }
    }

    nodes = [source | Enum.map(~w(left right), &%{node_id: &1, config: %{}})]
    {ledger, []} = WorkflowLedger.new(definition, nodes) |> WorkflowLedger.job_running()
    {ledger, source, nodes}
  end

  defp boundary(step_id) do
    Message.new(
      "job",
      step_id,
      "publish__start",
      "done",
      %{"step_id" => step_id, "outputs" => %{"value" => "#{step_id} result"}},
      headers: %{"mn.workflow.source_step_id" => step_id}
    )
  end

  defp complete(ledger, step_id) do
    {ledger, _, _} =
      WorkflowLedger.on_agent_event(ledger, step_id, :workflow_step_attempt_completed, %{})

    ledger
  end
end
