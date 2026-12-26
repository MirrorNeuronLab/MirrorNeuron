defmodule MirrorNeuron.Runtime.ErrorEnvelopeAndActionsTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runtime.AgentWorker.Actions
  alias MirrorNeuron.Runtime.ErrorEnvelope

  describe "ErrorEnvelope.normalize/2" do
    test "classifies timeout, heartbeat, progress, retry, and lease failures with retryability" do
      hb = ErrorEnvelope.normalize("Agent missed heartbeat check", step_id: "s1", attempt: 2)
      assert ErrorEnvelope.error?(hb)
      assert hb["schema_version"] == "mn.error.v1"
      assert hb["code"] == "workflow.step.heartbeat_timeout"
      assert hb["desc"] == "Workflow step missed heartbeat deadline"
      assert hb["details"]["category"] == "timeout"
      assert hb["details"]["retryable"] == false
      assert hb["details"]["step_id"] == "s1"
      assert hb["details"]["attempt"] == 2

      prog = ErrorEnvelope.normalize("Step exceeded progress deadline after 300s")
      assert prog["code"] == "workflow.step.progress_timeout"
      assert prog["details"]["retryable"] == false

      retry = ErrorEnvelope.normalize("Step retry budget exhausted")
      assert retry["code"] == "workflow.step.retry_exhausted"

      lease = ErrorEnvelope.normalize("Coordinator lease acquisition contended")
      assert lease["code"] == "scheduler.lease_unavailable"
      assert lease["details"]["category"] == "scheduler"
      assert lease["details"]["retryable"] == true
    end

    test "extracts command failure diagnostics and redacts inline credentials and sensitive detail keys" do
      reason = %{
        exit_code: 137,
        runner: "docker_worker",
        attempts: 1,
        stderr:
          "Connecting with Authorization: Bearer super-secret-jwt\napi_key=sk-live-999999 password: my-db-password\nKilled",
        api_token: "should-not-appear"
      }

      env =
        ErrorEnvelope.normalize(reason,
          component: "job_runner",
          agent_id: "worker-1",
          node: "node-a@127.0.0.1"
        )

      assert env["code"] == "runtime.command.failed"
      assert env["desc"] == "Command exited with code 137: Killed"
      assert env["details"]["exit_code"] == 137
      assert env["details"]["runner"] == "docker_worker"
      assert env["details"]["agent_id"] == "worker-1"
      refute env["details"]["logs"] =~ "super-secret-jwt"
      refute env["details"]["logs"] =~ "sk-live-999999"
      refute env["details"]["logs"] =~ "my-db-password"
      assert env["details"]["logs"] =~ "[REDACTED]"
    end

    test "recursively redacts sensitive keys inside map and list details" do
      reason = %{
        "message" => "upstream gateway error",
        "headers" => %{
          "Authorization" => "Bearer secret-header-token",
          "Set-Cookie" => "sid=secret-cookie",
          "X-Request-Id" => "req-42"
        },
        "nested" => [
          %{"client_secret" => "top-secret", "private_key" => "-----BEGIN KEY-----"},
          %{"safe_field" => "kept"}
        ]
      }

      env = ErrorEnvelope.normalize(reason)
      assert env["details"]["headers"]["Authorization"] == "[REDACTED]"
      assert env["details"]["headers"]["Set-Cookie"] == "[REDACTED]"
      assert env["details"]["headers"]["X-Request-Id"] == "req-42"

      assert [
               %{"client_secret" => "[REDACTED]", "private_key" => "[REDACTED]"},
               %{"safe_field" => "kept"}
             ] = env["details"]["nested"]
    end

    test "compacts envelopes exceeding 16 KiB and preserves idempotency on existing envelopes" do
      huge_map =
        Map.new(1..40, fn idx ->
          {"field_#{idx}", String.duplicate("x", 900)}
        end)

      compacted = ErrorEnvelope.normalize(Map.put(huge_map, "message", "oversized payload"))
      encoded = Jason.encode!(compacted)
      assert byte_size(encoded) <= 16 * 1024
      assert compacted["details"]["truncated"] == true

      renormalized =
        ErrorEnvelope.normalize(%{
          schema_version: "mn.error.v1",
          code: "custom.domain_error",
          desc: "Custom failure",
          details: %{"api_key" => "leak-me", "context" => "unit"}
        })

      assert renormalized["code"] == "custom.domain_error"
      assert ErrorEnvelope.desc(renormalized) == "Custom failure"
      assert renormalized["details"]["api_key"] == "[REDACTED]"
      assert renormalized["details"]["context"] == "unit"
    end
  end

  describe "AgentWorker.Actions.execute_actions/3" do
    test "delivers checkpoints, non-acked events, and route_not_matched diagnostics to coordinator" do
      edge = %{
        edge_id: "e-guarded",
        from_node: "planner",
        to_node: "executor",
        message_type: "plan.ready",
        routing_mode: "first_match",
        conditions: [%{"field" => "payload.approved", "equals" => true}]
      }

      state = %{
        job_id: "job-actions-unit",
        coordinator: self(),
        node: %{node_id: "planner", agent_type: "worker", config: %{}},
        outbound_edges: [edge],
        local_state: %{},
        runtime_context: %{}
      }

      incoming = %{
        "envelope" => %{"message_id" => "msg-1"},
        "headers" => %{},
        "payload" => %{"approved" => false}
      }

      assert :ok =
               Actions.execute_actions(
                 [
                   {:checkpoint, %{"cursor" => 7}},
                   {:event, :custom_observation, %{"note" => "checked"}},
                   {:emit, "plan.ready", %{"approved" => false}}
                 ],
                 incoming,
                 state
               )

      assert_receive {:agent_checkpoint, "planner", %{"cursor" => 7}}
      assert_receive {:agent_event, "planner", :custom_observation, %{"note" => "checked"}}

      assert_receive {:agent_event, "planner", :route_evaluated,
                      %{"edge_id" => "e-guarded", "matched" => false}}

      assert_receive {:agent_event, "planner", :route_not_matched,
                      %{
                        "from" => "planner",
                        "message_type" => "plan.ready",
                        "candidate_count" => 1
                      }}
    end
  end
end
