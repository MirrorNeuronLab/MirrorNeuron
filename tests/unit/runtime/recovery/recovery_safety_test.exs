defmodule MirrorNeuron.Runtime.RecoverySafetyTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Manifest
  alias MirrorNeuron.Runtime.RecoverySafety

  for {field, value} <- [
        {"manual_review_on_recovery", true},
        {"requires_approval", "yes"},
        {"unsafe", true},
        {"safe_to_retry", false},
        {"idempotent", "no"},
        {"side_effect", "external"},
        {"side_effects", "writes"}
      ] do
    test "an explicit #{field} restriction overrides replay keys in a mixed workflow" do
      config =
        %{"safe_to_retry" => true, "idempotency_key" => "stable"}
        |> Map.put(unquote(field), unquote(value))

      manifest = %Manifest{
        nodes: [
          %{node_id: "safe_reader", agent_type: "executor", config: %{"idempotent" => true}},
          %{node_id: "writer", agent_type: "module", config: config}
        ]
      }

      assert {:manual, reason} = RecoverySafety.decision(%{"status" => "running"}, manifest)
      assert reason =~ "writer"
      refute reason =~ "safe_reader"
    end
  end

  test "paused and forced-paused jobs stay paused even when every effect has a retry key" do
    node = %{
      node_id: "worker",
      agent_type: "executor",
      config: %{"recovery_idempotency_key" => "k"}
    }

    manifest = %Manifest{nodes: [node]}
    running = %{"status" => "running"}
    assert {:auto, _} = RecoverySafety.decision(running, manifest)
    assert {:manual, _} = RecoverySafety.decision(%{"status" => "paused"}, manifest)

    assert {:manual, "owner draining"} =
             RecoverySafety.decision(running, manifest, [],
               force_paused: true,
               force_paused_reason: "owner draining"
             )
  end

  test "agent observations never participate in clean-restart eligibility" do
    manifest = %Manifest{nodes: [%{node_id: "worker", agent_type: "router", config: %{}}]}
    job = %{"status" => "running", "recovery_policy" => "local_restart"}

    corrupt_retired_observation = %{
      "agent_id" => "worker",
      "metadata" => %{"recovery_state" => "not-base64"},
      "inflight_message" => %{"retired" => true}
    }

    assert {:auto, reason} =
             RecoverySafety.decision(job, manifest, [corrupt_retired_observation])

    assert reason =~ "clean job attempt"
  end

  test "retry-safe executor permits an automatic clean attempt" do
    manifest =
      %Manifest{
        nodes: [
          %{node_id: "worker", agent_type: "executor", config: %{"safe_to_retry" => true}}
        ]
      }

    job = %{"status" => "running", "recovery_policy" => "local_restart"}

    assert {:auto, _reason} = RecoverySafety.decision(job, manifest)
  end

  test "effectful node without a retry declaration requires operator approval" do
    manifest = %Manifest{nodes: [%{node_id: "worker", agent_type: "executor", config: %{}}]}
    job = %{"status" => "running", "recovery_policy" => "local_restart"}

    assert {:manual, reason} = RecoverySafety.decision(job, manifest)
    assert reason =~ "worker"
    assert reason =~ "do not declare retry safety"
  end

  test "manual recovery policy remains paused until approval" do
    manifest = %Manifest{nodes: [%{node_id: "worker", agent_type: "router", config: %{}}]}
    job = %{"status" => "running", "recovery_policy" => "manual_recover"}

    assert {:manual, reason} = RecoverySafety.decision(job, manifest)
    assert reason =~ "manual restart approval"
  end

  test "manual approval authorizes a clean attempt without restoring state" do
    manifest = %Manifest{nodes: [%{node_id: "worker", agent_type: "executor", config: %{}}]}
    job = %{"status" => "paused", "recovery_policy" => "manual_recover"}

    assert {:auto, reason} = RecoverySafety.decision(job, manifest, [], manual_resume: true)
    assert reason =~ "operator authorized"
  end
end
