defmodule MirrorNeuron.Runtime.LifecycleAttemptsTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Manifest
  alias MirrorNeuron.Runtime.LifecyclePolicy

  @now ~U[2026-01-01 12:00:00Z]

  test "a disabled policy is exhausted immediately" do
    assert {:exhausted, info} =
             LifecyclePolicy.attempt_decision(%{"enabled" => false}, [], @now)

    assert info["reason"] =~ "is disabled"
    assert info["wait_until"] == nil
  end

  test "allows attempts until the window is full, then reports when it resets" do
    policy = %{"type" => "restart", "attempts" => 2, "interval_ms" => 60_000}

    assert {:allowed, %{"attempt" => 1, "attempts_remaining" => 1}} =
             LifecyclePolicy.attempt_decision(policy, [], @now)

    history = [
      %{"at" => "2026-01-01T11:59:30Z"},
      %{"at" => "2026-01-01T11:59:50Z"},
      %{"at" => "2025-12-31T00:00:00Z"},
      %{"at" => "not a time"}
    ]

    assert LifecyclePolicy.active_attempt_count(policy, history, @now) == 2
    assert {:exhausted, info} = LifecyclePolicy.attempt_decision(policy, history, @now)
    assert info["reason"] == "restart attempts exhausted"
    assert info["wait_ms"] == 30_000
  end

  test "an unlimited policy never runs out" do
    policy = %{"unlimited" => true, "delay_ms" => 5}

    assert {:allowed, %{"attempts_remaining" => nil, "delay_ms" => 5}} =
             LifecyclePolicy.attempt_decision(policy, [], @now)
  end

  test "computes bounded delays for each delay function" do
    base = %{"delay_ms" => 100, "max_delay_ms" => 450}

    assert LifecyclePolicy.delay_ms(Map.put(base, "delay_function", "constant"), 4) == 100
    assert LifecyclePolicy.delay_ms(Map.put(base, "delay_function", "exponential"), 3) == 400
    assert LifecyclePolicy.delay_ms(Map.put(base, "delay_function", "exponential"), 9) == 450
    assert LifecyclePolicy.delay_ms(Map.put(base, "delay_function", "fibonacci"), 1) == 100
    assert LifecyclePolicy.delay_ms(Map.put(base, "delay_function", "fibonacci"), 2) == 100
    assert LifecyclePolicy.delay_ms(Map.put(base, "delay_function", "fibonacci"), 4) == 300
    assert LifecyclePolicy.delay_ms(%{"delay_ms" => "250"}, 1) == 250
    assert LifecyclePolicy.delay_ms(%{"delay_ms" => -1}, 1) == 0
    assert LifecyclePolicy.delay_ms(nil, 1) == 0
  end

  test "keeps only the most recent history entries" do
    history = Enum.map(1..50, &%{"at" => "#{&1}"})
    updated = LifecyclePolicy.append_history(history, :restart, {:down, 1}, @now)

    assert length(updated) == 50
    assert List.last(updated)["action"] == "restart"
    assert List.last(updated)["reason"] == "{:down, 1}"
    assert List.last(updated)["at"] =~ "2026-01-01T12:00:00"
  end

  test "reports invalid policy fields for the job and its nodes" do
    manifest =
      struct(Manifest,
        policies: %{
          "restart" => %{"attempts" => -1, "mode" => "never", "delay_function" => 7},
          "reschedule" => %{"unlimited" => "yes", "delay_ms" => "soon"}
        },
        nodes: [%{node_id: "worker", policies: "all"}]
      )

    errors = LifecyclePolicy.validate_manifest(manifest)

    assert "policies.restart.attempts must be a non-negative integer" in errors
    assert "policies.restart.mode has unsupported value \"never\"" in errors
    assert "policies.restart.delay_function has unsupported value 7" in errors
    assert "policies.reschedule.unlimited must be a boolean" in errors
    assert "nodes.worker.policies must be an object" in errors

    assert LifecyclePolicy.validate_policy_container([], nil, "policies") == []

    assert LifecyclePolicy.validate_policy_container(
             [],
             %{"restart" => 1, "reschedule" => 2},
             "policies"
           ) == [
             "policies.reschedule must be an object",
             "policies.restart must be an object"
           ]
  end

  test "falls back to stored or default policies when a job has no manifest" do
    stored = %{"attempts" => 9}

    assert LifecyclePolicy.restart_policy_from_job(%{"restart_policy" => stored}) == stored
    assert LifecyclePolicy.reschedule_policy_from_job(%{"reschedule_policy" => stored}) == stored

    assert %{"enabled" => false} =
             LifecyclePolicy.restart_policy_from_job(%{"recovery_policy" => "manual_recover"})

    assert %{"attempts" => 1} =
             LifecyclePolicy.reschedule_policy_from_job(%{
               "recovery_policy" => "cluster_recover"
             })
  end

  test "normalizes job types and exposes supported values" do
    assert LifecyclePolicy.normalize_job_type(:SERVICE) == "service"
    assert LifecyclePolicy.normalize_job_type("unknown") == "batch"
    assert "delay" in LifecyclePolicy.supported_restart_modes()
    assert "fibonacci" in LifecyclePolicy.supported_delay_functions()
    assert {:ok, _at, 0} = DateTime.from_iso8601(LifecyclePolicy.iso_after(10))
  end
end
