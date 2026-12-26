defmodule MirrorNeuron.Scheduler.NodeAdmissionStateUnitTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runtime.NodeAdmissionState

  defp node_capacity do
    %{
      "resources" => %{"cpu_cores" => 8, "memory_mb" => 16_384, "disk_mb" => 50_000},
      "available" => %{"cpu_cores" => 8, "memory_mb" => 16_384, "disk_mb" => 50_000},
      "devices" => [],
      "gpu_ratio" => 1,
      "managed_usage" => %{}
    }
  end

  test "decode normalizes empty maps for queue/deferred and rejects unsupported schemas" do
    raw =
      NodeAdmissionState.new()
      |> Map.put("queue", %{})
      |> Map.put("deferred", %{})

    assert {:ok, decoded} = NodeAdmissionState.decode(raw)
    assert decoded["queue"] == []
    assert decoded["deferred"] == []

    assert {:error, :unsupported_node_admission_state} =
             NodeAdmissionState.decode(%{"schema_version" => 2})

    assert {:error, :unsupported_node_admission_state} =
             NodeAdmissionState.decode(Map.put(NodeAdmissionState.new(), "queue", %{"a" => 1}))
  end

  test "exclusive reservation blocks submit_now, fences stale generations, and promotes queued work on release" do
    state = NodeAdmissionState.new()

    run1 = %{
      "run_id" => "run-1",
      "job_name" => "first",
      "capacity" => node_capacity()
    }

    assert {:ok, state, %{"state" => "preparing", "generation" => 1}} =
             NodeAdmissionState.transition(state, "submit_now", run1)

    # Idempotent re-submit returns existing preparing receipt without bumping generation.
    assert {:ok, ^state, %{"state" => "preparing", "generation" => 1}} =
             NodeAdmissionState.transition(state, "submit", run1)

    # Second exclusive run fails submit_now while run-1 holds the node, but queues via submit.
    run2 = %{
      "run_id" => "run-2",
      "job_name" => "second",
      "capacity" => node_capacity()
    }

    assert {:error, {:admission_blocked, %{"accepted" => false, "state" => "queued"}}} =
             NodeAdmissionState.transition(state, "submit_now", run2)

    assert {:ok, state, %{"state" => "queued", "position" => 1}} =
             NodeAdmissionState.transition(state, "submit", run2)

    # Cannot cancel already-admitted run-1 without before_start: true.
    assert {:error, :run_already_admitted} =
             NodeAdmissionState.transition(state, "cancel", %{"run_id" => "run-1"})

    # Generation fencing rejects stale commit, cleanup_pending, and release calls.
    assert {:error, :stale_node_reservation} =
             NodeAdmissionState.transition(state, "commit", %{
               "run_id" => "run-1",
               "generation" => 99
             })

    assert {:ok, state, %{"status" => "committed"}} =
             NodeAdmissionState.transition(state, "commit", %{
               "run_id" => "run-1",
               "generation" => 1
             })

    # Active in-flight request blocks premature reservation release.
    assert {:ok, state, %{"status" => "acquired", "token" => "req-1"}} =
             NodeAdmissionState.transition(state, "request_acquire", %{
               "run_id" => "run-1",
               "generation" => 1,
               "token" => "req-1"
             })

    assert {:error, :node_requests_active} =
             NodeAdmissionState.transition(state, "release", %{
               "run_id" => "run-1",
               "generation" => 1
             })

    assert {:ok, state, %{"status" => "released"}} =
             NodeAdmissionState.transition(state, "request_release", %{
               "run_id" => "run-1",
               "token" => "req-1"
             })

    assert {:ok, state, %{"status" => "released"}} =
             NodeAdmissionState.transition(state, "release", %{
               "run_id" => "run-1",
               "generation" => 1
             })

    assert {:ok, state, [_promoted]} =
             NodeAdmissionState.transition(state, "promote", %{"capacity" => node_capacity()})

    assert %{"state" => "preparing", "generation" => 2} =
             NodeAdmissionState.receipt(state, "run-2")
  end

  test "defer moves queued run to deferred until not_before is due" do
    state = NodeAdmissionState.new()

    {:ok, state, _} =
      NodeAdmissionState.transition(state, "submit_now", %{
        "run_id" => "holder",
        "capacity" => node_capacity()
      })

    {:ok, state, _} =
      NodeAdmissionState.transition(state, "submit", %{
        "run_id" => "waiter",
        "capacity" => node_capacity()
      })

    future =
      DateTime.utc_now()
      |> DateTime.add(3600, :second)
      |> DateTime.to_iso8601()

    assert {:ok, state, %{"state" => "queued", "not_before" => ^future}} =
             NodeAdmissionState.transition(state, "defer", %{
               "run_id" => "waiter",
               "not_before" => future
             })

    {:ok, state, _} =
      NodeAdmissionState.transition(state, "release", %{
        "run_id" => "holder",
        "generation" => 1
      })

    # Still in the future, so promote keeps waiter deferred.
    {:ok, state, []} =
      NodeAdmissionState.transition(state, "promote", %{"capacity" => node_capacity()})

    assert state["reservations"] == %{}
    assert length(state["deferred"]) == 1

    past =
      DateTime.utc_now()
      |> DateTime.add(-10, :second)
      |> DateTime.to_iso8601()

    {:ok, state, _} =
      NodeAdmissionState.transition(state, "defer", %{
        "run_id" => "waiter",
        "not_before" => past
      })

    {:ok, state, [%{"run_id" => "waiter", "generation" => 2}]} =
      NodeAdmissionState.transition(state, "promote", %{"capacity" => node_capacity()})

    assert state["deferred"] == []
  end
end
