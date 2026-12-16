defmodule MirrorNeuron.Runtime.AutoFixExecutionTest do
  use MirrorNeuron.RuntimeExecutionCase, async: false

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.RuntimeTest.AutoFixAdvisorRunner
  alias MirrorNeuron.RuntimeTest.AutoFixEchoRunner
  alias MirrorNeuron.RuntimeTest.AutoFixFetchRunner

  @control %{
    "required" => true,
    "failure_policy" => "fail_workflow",
    "timeout_seconds" => 5,
    "retry" => %{"max_attempts" => 1, "backoff_seconds" => 0}
  }

  defp manifest(decision) do
    %{
      "manifest_version" => "1.0",
      "graph_id" => "auto_fix_runtime",
      "entrypoints" => ["fetch"],
      "initial_inputs" => %{"fetch" => [%{"query" => "charging adoption"}]},
      "flow" => %{
        "steps" => [
          %{"id" => "fetch", "run" => "fetch", "label" => "Fetch", "control" => @control},
          %{"id" => "report", "run" => "report", "label" => "Report", "control" => @control}
        ],
        "graph" => %{
          "edges" => [
            %{
              "id" => "fetch_to_report",
              "from" => "fetch",
              "to" => "report",
              "event" => "fetch_done",
              "accepts" => ["done"],
              "required" => true
            }
          ]
        },
        "auto_fix" => %{
          "enabled" => true,
          "advisor" => "mn_auto_fix_advisor",
          "actions" => ["retry", "retry_with_hint", "substitute", "abort"],
          "substitutes" => %{"fetch" => ["fetch_cached"]},
          "templates" => %{
            "mn_auto_fix_advisor" => %{
              "agent_id" => "mn_auto_fix_advisor",
              "run" => "mn_auto_fix_advisor",
              "label" => "Auto-fix advisor",
              "control" => @control
            },
            "fetch_cached" => %{
              "agent_id" => "fetch_cached",
              "run" => "fetch_cached",
              "label" => "Cached fetch",
              "control" => @control
            }
          }
        }
      },
      "nodes" => [
        executor("fetch", AutoFixFetchRunner, %{}),
        executor("mn_auto_fix_advisor", AutoFixAdvisorRunner, %{"test_decision" => decision}),
        executor("fetch_cached", AutoFixEchoRunner, %{
          "test_step" => "fetch_cached",
          "test_emit" => "cached_done"
        }),
        executor("report", AutoFixEchoRunner, %{
          "test_step" => "report",
          "test_emit" => "workflow_done"
        }),
        %{
          "node_id" => "report_sink",
          "agent_type" => "aggregator",
          "config" => %{
            "complete_on_message" => true,
            "terminal_sink" => true,
            "complete_run" => true
          }
        }
      ],
      "edges" => [
        %{"from_node" => "fetch", "to_node" => "report", "message_type" => "fetch_done"},
        %{"from_node" => "report", "to_node" => "report_sink", "message_type" => "workflow_done"}
      ],
      "policies" => %{"recovery_mode" => "local_restart"}
    }
  end

  defp executor(id, runner, config) do
    %{
      "node_id" => id,
      "agent_type" => "executor",
      "config" => Map.merge(%{"runner_module" => runner, "output_message_type" => nil}, config)
    }
  end

  defp event_types(job_id) do
    {:ok, events} = MirrorNeuron.events(job_id)
    Enum.map(events, & &1["type"])
  end

  test "a retry with a hint repairs a failed step and the run completes" do
    decision = %{
      "action" => "retry_with_hint",
      "reason" => "the source refused the connection",
      "hint" => "Use the mirror endpoint."
    }

    assert {:ok, job_id, job} = run_manifest(manifest(decision), await: true, timeout: 8_000)
    assert job["status"] == "completed"

    steps = get_in(job, ["workflow_state", "steps"])
    assert steps["fetch"]["status"] == "completed"
    assert steps["fetch"]["attempt_count"] == 2
    assert steps["auto_fix_1"]["status"] == "completed"
    assert steps["report"]["status"] == "completed"

    assert [%{"action" => "retry_with_hint", "status" => "applied"}] =
             get_in(job, ["workflow_state", "auto_fix", "repairs"])

    types = event_types(job_id)
    assert "workflow_auto_fix_requested" in types
    assert "workflow_auto_fix_applied" in types
    refute "job_failed" in types

    RedisStore.delete_job(job_id)
  end

  test "a substitute replaces the failed step and downstream work runs from its output" do
    decision = %{
      "action" => "substitute",
      "template" => "fetch_cached",
      "reason" => "source down"
    }

    assert {:ok, job_id, job} = run_manifest(manifest(decision), await: true, timeout: 8_000)
    assert job["status"] == "completed"

    steps = get_in(job, ["workflow_state", "steps"])
    assert steps["fetch"]["status"] == "skipped"
    assert steps["fetch"]["replaced_by"] == "fetch__fix_1"
    assert steps["fetch__fix_1"]["status"] == "completed"
    assert steps["report"]["status"] == "completed"
    assert get_in(job, ["result", "output", "last_message", "input", "parents"]) |> is_list()

    RedisStore.delete_job(job_id)
  end

  test "an abort decision fails the run with the original error" do
    decision = %{"action" => "abort", "reason" => "credentials are missing"}

    assert {:ok, job_id, job} = run_manifest(manifest(decision), await: true, timeout: 8_000)
    assert job["status"] == "failed"
    assert get_in(job, ["workflow_state", "steps", "fetch", "status"]) == "failed"
    assert "workflow_auto_fix_failed" in event_types(job_id)

    RedisStore.delete_job(job_id)
  end
end
