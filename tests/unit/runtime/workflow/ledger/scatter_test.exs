defmodule MirrorNeuron.Runtime.WorkflowLedger.ScatterTest do
  use MirrorNeuron.WorkflowLedgerCase, async: true

  alias MirrorNeuron.Runtime.WorkflowLedger

  test "scatters items into mapped steps and gathers their outputs" do
    state =
      dag_state(["source", "worker", "collect"], [
        edge("source", "worker"),
        edge("worker", "collect")
      ])

    {state, [_]} = receive_message(state, "source")

    {state, events, []} =
      WorkflowLedger.on_agent_event(
        state,
        "source",
        :workflow_step_scatter,
        %{"target" => "worker", "items" => [%{"id" => 1}, %{"id" => 2}]},
        timestamp(1)
      )

    assert Enum.any?(events, &(&1.type == :workflow_step_scattered))

    assert get_in(state, ["steps", "worker", "status"]) == "skipped"

    {state, _, worker_actions} = complete_with_actions(state, "source")

    assert Enum.map(worker_actions, fn {:redeliver, step_id, _, _} -> step_id end) == [
             "worker[0]",
             "worker[1]"
           ]

    assert {^state, [], []} = reconcile(state, timestamp(2))

    state =
      Enum.reduce(worker_actions, state, fn {:redeliver, _step_id, _agent_id, message}, acc ->
        acc |> receive_workflow_message(message) |> elem(0)
      end)

    {state, [_]} = receive_message(state, "collect")
    state = complete_step(state, "worker[0]")

    {state, _, [{:redeliver, "collect", "collect", message}]} =
      complete_with_actions(state, "worker[1]")

    {state, [_]} = receive_workflow_message(state, message)
    assert get_in(state, ["steps", "collect", "status"]) == "running"
  end

  test "restores mapped items and expanded edges after a coordinator restart" do
    step_specs = ["source", "worker", "collect"]
    edges = [edge("source", "worker"), edge("worker", "collect")]
    state = dag_state(step_specs, edges)
    {state, [_]} = receive_message(state, "source")

    {state, _, []} =
      WorkflowLedger.on_agent_event(
        state,
        "source",
        :workflow_step_scatter,
        %{"target" => "worker", "items" => [%{"id" => 1}, %{"id" => 2}]},
        timestamp(1)
      )

    restored =
      WorkflowLedger.new(
        dag_manifest(step_specs, edges),
        dag_nodes(step_specs),
        %{"workflow_state" => state}
      )

    assert Map.has_key?(restored["steps"], "worker[0]")
    assert Map.has_key?(restored["steps"], "worker[1]")
    assert Enum.any?(restored["edges"], &(&1["from"] == "worker[0]" and &1["to"] == "collect"))
  end

  test "tracks a mapped worker failure against the mapped item" do
    state = dag_state(["source", "worker"], [edge("source", "worker")])
    {state, [_]} = receive_message(state, "source")

    {state, _, _} =
      WorkflowLedger.on_agent_event(
        state,
        "source",
        :workflow_step_scatter,
        %{"target" => "worker", "items" => [%{"id" => 1}]},
        timestamp(1)
      )

    {state, _, [{:redeliver, "worker[0]", "worker", message}]} =
      complete_with_actions(state, "source")

    {state, [_]} = receive_workflow_message(state, message)

    {state, _, [{:fail_job, "worker[0]", "worker lost"}]} =
      WorkflowLedger.on_agent_failed(state, "worker", "worker lost", timestamp(3))

    assert get_in(state, ["steps", "worker[0]", "status"]) == "failed"
  end

  test "a paused run dispatches mapped items only after it resumes" do
    state = dag_state(["source", "worker"], [edge("source", "worker")])
    {state, [_]} = receive_message(state, "source")
    state = scatter(state, "worker", [%{"id" => 1}])
    {state, _} = WorkflowLedger.pause(state, timestamp(1))

    {state, _, []} = complete_with_actions(state, "source")
    assert get_in(state, ["steps", "worker[0]", "status"]) == "pending"

    {state, []} = WorkflowLedger.resume(state, timestamp(2))
    assert {_, _, [{:redeliver, "worker[0]", "worker", _}]} = reconcile(state, timestamp(2))
  end

  test "a restored checkpoint delivery is left to recovery's reconcile" do
    state = dag_state(["source", "worker"], [edge("source", "worker")])
    {state, [_]} = receive_message(state, "source")

    state =
      state
      |> scatter("worker", [%{"id" => 1}])
      |> put_in(["steps", "worker[0]", "checkpoint_retry_delivery"], true)

    {state, _, []} = complete_with_actions(state, "source")
    assert get_in(state, ["steps", "worker[0]", "status"]) == "pending"
  end

  defp scatter(state, target, items) do
    {state, _, []} =
      WorkflowLedger.on_agent_event(
        state,
        "source",
        :workflow_step_scatter,
        %{"target" => target, "items" => items},
        timestamp(1)
      )

    state
  end
end
