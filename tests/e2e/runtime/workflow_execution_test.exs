defmodule MirrorNeuron.Runtime.WorkflowExecutionTest do
  use MirrorNeuron.RuntimeExecutionCase, async: false

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.Delivery
  alias MirrorNeuron.Runtime.DeliveryChannels
  alias MirrorNeuron.RuntimeTest.HandlerStepRunner
  alias MirrorNeuron.RuntimeTest.ScatterStepRunner
  alias MirrorNeuron.RuntimeTest.WorkflowFirstRunner
  alias MirrorNeuron.RuntimeTest.WorkflowSecondRunner
  alias MirrorNeuron.RuntimeTest.ContextRouterAgent

  test "runs a manifest to completion and persists job state" do
    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "research_test",
      "entrypoints" => ["ingress"],
      "initial_inputs" => %{
        "ingress" => [%{"text" => "Summarize charging adoption"}]
      },
      "nodes" => [
        %{
          "node_id" => "ingress",
          "agent_type" => "router",
          "role" => "root_coordinator",
          "config" => %{"emit_type" => "research_request"}
        },
        %{"node_id" => "router", "agent_type" => "router"},
        %{
          "node_id" => "sink",
          "agent_type" => "aggregator",
          "config" => %{
            "complete_on_message" => true,
            "terminal_sink" => true,
            "complete_run" => true
          }
        }
      ],
      "edges" => [
        %{"from_node" => "ingress", "to_node" => "router", "message_type" => "research_request"},
        %{"from_node" => "router", "to_node" => "sink", "message_type" => "research_request"}
      ],
      "policies" => %{"recovery_mode" => "local_restart"}
    }

    assert {:ok, job_id, job} = run_manifest(manifest, await: true, timeout: 2_000)
    assert job_id =~ ~r/^rt-[a-f0-9]{8}$/
    assert job["status"] == "completed"

    assert {:ok, persisted_job} = MirrorNeuron.inspect_job(job_id)
    assert persisted_job["status"] == "completed"

    assert {:ok, agents} = MirrorNeuron.inspect_agents(job_id)
    assert Enum.any?(agents, &(&1["agent_id"] == "ingress"))
    assert Enum.any?(agents, &(&1["agent_id"] == "sink"))

    assert {:ok, events} = MirrorNeuron.events(job_id)
    assert Enum.any?(events, &(&1["type"] == "job_completed"))

    wait_until(fn -> agent_unregistered?(job_id, "ingress") end, 2_000)
    wait_until(fn -> agent_unregistered?(job_id, "router") end, 2_000)
    wait_until(fn -> agent_unregistered?(job_id, "sink") end, 2_000)

    RedisStore.delete_job(job_id)
  end

  test "routes a multi-agent logical step through source, join, and sink boundaries" do
    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "step_boundary_runtime",
      "entrypoints" => ["analyze__start"],
      "initial_inputs" => %{
        "analyze__start" => [%{"args" => [], "kwargs" => %{"request" => "Acme"}}]
      },
      "flow" => %{
        "steps" => [
          %{
            "id" => "analyze",
            "run" => "analyze__start",
            "agent_id" => "analyze__start",
            "agent_ids" => [
              "analyze__start",
              "analyze__research_a",
              "analyze__research_b",
              "analyze__join",
              "analyze__end"
            ],
            "control" => %{
              "required" => true,
              "failure_policy" => "fail_workflow",
              "timeout_seconds" => 5,
              "retry" => %{"max_attempts" => 1, "backoff_seconds" => 0}
            }
          }
        ],
        "graph" => %{"edges" => []}
      },
      "nodes" => [
        %{
          "node_id" => "analyze__start",
          "agent_type" => "step_source",
          "config" => %{
            "step_id" => "analyze",
            "required_upstreams" => [],
            "fields" => %{
              "request" => %{"$ref" => "run_input", "path" => ["request"]}
            },
            "output_message_type" => "analyze_started"
          }
        },
        %{
          "node_id" => "analyze__research_a",
          "agent_type" => "router",
          "config" => %{"emit_type" => "research_a_completed"}
        },
        %{
          "node_id" => "analyze__research_b",
          "agent_type" => "router",
          "config" => %{"emit_type" => "research_b_completed"}
        },
        %{
          "node_id" => "analyze__join",
          "agent_type" => "step_join",
          "config" => %{
            "expected_sources" => ["analyze__research_a", "analyze__research_b"],
            "output_keys" => %{
              "analyze__research_a" => "research_a",
              "analyze__research_b" => "research_b"
            },
            "output_message_type" => "research_joined"
          }
        },
        %{
          "node_id" => "analyze__end",
          "agent_type" => "step_sink",
          "config" => %{
            "step_id" => "analyze",
            "fields" => %{"result" => %{"$ref" => "flow_output"}},
            "output_message_type" => "analyze_completed"
          }
        },
        %{
          "node_id" => "workflow__terminal",
          "agent_type" => "aggregator",
          "config" => %{
            "complete_after" => 1,
            "terminal_sink" => true,
            "complete_run" => true
          }
        }
      ],
      "edges" => [
        %{
          "from_node" => "analyze__start",
          "to_node" => "analyze__research_a",
          "message_type" => "analyze_started"
        },
        %{
          "from_node" => "analyze__start",
          "to_node" => "analyze__research_b",
          "message_type" => "analyze_started"
        },
        %{
          "from_node" => "analyze__research_a",
          "to_node" => "analyze__join",
          "message_type" => "research_a_completed"
        },
        %{
          "from_node" => "analyze__research_b",
          "to_node" => "analyze__join",
          "message_type" => "research_b_completed"
        },
        %{
          "from_node" => "analyze__join",
          "to_node" => "analyze__end",
          "message_type" => "research_joined"
        },
        %{
          "from_node" => "analyze__end",
          "to_node" => "workflow__terminal",
          "message_type" => "analyze_completed"
        }
      ],
      "policies" => %{"recovery_mode" => "local_restart"}
    }

    assert {:ok, job_id, job} = run_manifest(manifest, await: true, timeout: 3_000)
    assert job["status"] == "completed"
    assert get_in(job, ["workflow_state", "steps", "analyze", "status"]) == "completed"
    assert get_in(job, ["result", "output", "last_message", "outputs", "result"])

    assert {:ok, events} = MirrorNeuron.events(job_id)
    assert Enum.any?(events, &(&1["type"] == "step_source_dispatched"))
    assert Enum.any?(events, &(&1["type"] == "step_join_completed"))
    assert Enum.any?(events, &(&1["type"] == "step_sink_completed"))

    RedisStore.delete_job(job_id)
  end

  test "workflow steps complete through ledger before terminal sink completes the run" do
    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "workflow_complete_guard",
      "entrypoints" => ["step_a"],
      "flow" => %{
        "steps" => [
          %{
            "id" => "step_a",
            "run" => "step_a",
            "label" => "Step A",
            "control" => %{
              "required" => true,
              "failure_policy" => "fail_workflow",
              "timeout_seconds" => 5,
              "retry" => %{"max_attempts" => 1, "backoff_seconds" => 0}
            }
          },
          %{
            "id" => "step_b",
            "run" => "step_b",
            "label" => "Step B",
            "control" => %{
              "required" => true,
              "failure_policy" => "fail_workflow",
              "timeout_seconds" => 5,
              "retry" => %{"max_attempts" => 1, "backoff_seconds" => 0}
            }
          }
        ],
        "graph" => %{
          "edges" => [
            %{
              "id" => "step_a_to_step_b",
              "from" => "step_a",
              "to" => "step_b",
              "event" => "step_a_done",
              "accepts" => ["done"],
              "required" => true
            }
          ]
        }
      },
      "nodes" => [
        %{
          "node_id" => "step_a",
          "agent_type" => "executor",
          "config" => %{
            "runner_module" => WorkflowFirstRunner,
            "output_message_type" => nil
          }
        },
        %{
          "node_id" => "step_b",
          "agent_type" => "executor",
          "config" => %{
            "runner_module" => WorkflowSecondRunner,
            "output_message_type" => nil
          }
        },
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
        %{"from_node" => "step_a", "to_node" => "step_b", "message_type" => "step_a_done"},
        %{
          "from_node" => "step_b",
          "to_node" => "report_sink",
          "message_type" => "workflow_done"
        }
      ],
      "initial_inputs" => %{"step_a" => [%{"value" => "start"}]},
      "policies" => %{"recovery_mode" => "local_restart"}
    }

    assert {:ok, job_id, job} = run_manifest(manifest, await: true, timeout: 3_000)
    assert job["status"] == "completed"
    assert get_in(job, ["result", "agent_id"]) == "report_sink"
    assert get_in(job, ["result", "output", "last_message", "done"]) == true
    assert get_in(job, ["result", "output", "last_message", "payload", "from"]) == "step_a"
    assert get_in(job, ["workflow_state", "steps", "step_a", "status"]) == "completed"
    assert get_in(job, ["workflow_state", "steps", "step_b", "status"]) == "completed"

    wait_until(
      fn ->
        DeliveryChannels.depth(job_id, Delivery.coordinator_agent_id(), :control) == {:ok, 0}
      end,
      1_000
    )

    assert {:ok, 0} = DeliveryChannels.depth(job_id, Delivery.coordinator_agent_id(), :control)

    wait_until(fn -> event_count(job_id, "job_completed") == 1 end, 1_000)
    assert {:ok, events} = MirrorNeuron.events(job_id)
    assert Enum.count(events, &(&1["type"] == "job_completed")) == 1

    RedisStore.delete_job(job_id)
  end

  test "a dependent step starts when its parents complete, without waiting for a poll" do
    disable_fallback_timers()

    edges = [{"start", "left"}, {"start", "right"}, {"left", "join"}, {"right", "join"}]
    edges = edges ++ [{"join", "finish"}]
    steps = ["start", "left", "right", "join", "finish"]

    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "dependent_step_wake_up",
      "entrypoints" => ["start"],
      "initial_inputs" => %{"start" => [%{"value" => "go"}]},
      "flow" => %{
        "steps" =>
          for id <- steps do
            %{
              "id" => id,
              "run" => id,
              "control" => %{
                "required" => true,
                "failure_policy" => "fail_workflow",
                "timeout_seconds" => 30,
                "retry" => %{"max_attempts" => 1, "backoff_seconds" => 0}
              }
            }
          end,
        "graph" => %{
          "edges" =>
            for {from, to} <- edges do
              %{"id" => "#{from}_to_#{to}", "from" => from, "to" => to, "accepts" => ["done"]}
            end
        }
      },
      "nodes" =>
        for id <- steps do
          %{
            "node_id" => id,
            "agent_type" => "executor",
            "config" => %{
              "runner_module" => HandlerStepRunner,
              "test_outputs" => %{"from" => id},
              "output_message_type" => "#{id}_done"
            }
          }
        end ++
          [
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
      "edges" =>
        for {from, to} <- edges ++ [{"finish", "report_sink"}] do
          %{"from_node" => from, "to_node" => to, "message_type" => "#{from}_done"}
        end,
      "policies" => %{"recovery_mode" => "local_restart"}
    }

    assert {:ok, job_id, job} = run_manifest(manifest, await: true, timeout: 5_000)
    assert job["status"] == "completed"

    for id <- steps do
      assert get_in(job, ["workflow_state", "steps", id, "status"]) == "completed"
      assert get_in(job, ["workflow_state", "steps", id, "attempt_count"]) == 1
    end

    RedisStore.delete_job(job_id)
  end

  test "scattered steps start when their source completes, without waiting for a poll" do
    disable_fallback_timers()
    steps = ["source", "worker", "collect"]
    mapped = ["worker[0]", "worker[1]", "worker[2]"]

    handler = fn id ->
      %{
        "runner_module" => HandlerStepRunner,
        "test_outputs" => %{"from" => id},
        "output_message_type" => "#{id}_done"
      }
    end

    configs = %{
      "source" => %{
        "runner_module" => ScatterStepRunner,
        "test_target" => "worker",
        "test_items" => [%{"id" => 1}, %{"id" => 2}, %{"id" => 3}],
        "output_message_type" => nil
      },
      "worker" => handler.("worker"),
      "collect" => handler.("collect")
    }

    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "scattered_step_wake_up",
      "entrypoints" => ["source"],
      "initial_inputs" => %{"source" => [%{"value" => "go"}]},
      "flow" => %{
        "steps" =>
          for id <- steps do
            %{
              "id" => id,
              "run" => id,
              "control" => %{
                "required" => true,
                "failure_policy" => "fail_workflow",
                "timeout_seconds" => 30,
                "retry" => %{"max_attempts" => 1, "backoff_seconds" => 0}
              }
            }
          end,
        "graph" => %{
          "edges" =>
            for {from, to} <- [{"source", "worker"}, {"worker", "collect"}] do
              %{"id" => "#{from}_to_#{to}", "from" => from, "to" => to, "accepts" => ["done"]}
            end
        }
      },
      "nodes" =>
        for id <- steps do
          %{"node_id" => id, "agent_type" => "executor", "config" => configs[id]}
        end ++
          [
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
      "edges" =>
        for {from, to} <- [
              {"source", "worker"},
              {"worker", "collect"},
              {"collect", "report_sink"}
            ] do
          %{"from_node" => from, "to_node" => to, "message_type" => "#{from}_done"}
        end,
      "policies" => %{"recovery_mode" => "local_restart"}
    }

    assert {:ok, job_id, job} = run_manifest(manifest, await: true, timeout: 5_000)
    assert job["status"] == "completed"

    for id <- ["source", "collect" | mapped] do
      assert get_in(job, ["workflow_state", "steps", id, "status"]) == "completed"
      assert get_in(job, ["workflow_state", "steps", id, "attempt_count"]) == 1
    end

    RedisStore.delete_job(job_id)
  end

  @tag :tmp_dir
  test "a definition step receives run inputs and outputs through handler steps", %{
    tmp_dir: tmp_dir
  } do
    environment = %{
      "MN_JOB_SHARED_STORAGE_ROOT" => Path.join(tmp_dir, "submissions/submission-1"),
      "MN_STORAGE_SUBMISSION_ID" => "submission-1"
    }

    previous = System.get_env("MN_RUNTIME_SHARED_STORAGE_ROOT")
    System.put_env("MN_RUNTIME_SHARED_STORAGE_ROOT", tmp_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("MN_RUNTIME_SHARED_STORAGE_ROOT", previous),
        else: System.delete_env("MN_RUNTIME_SHARED_STORAGE_ROOT")
    end)

    step = fn id, agent_ids ->
      %{
        "id" => id,
        "run" => id,
        "agent_id" => hd(agent_ids),
        "agent_ids" => agent_ids,
        "control" => %{
          "required" => true,
          "failure_policy" => "fail_workflow",
          "timeout_seconds" => 5,
          "retry" => %{"max_attempts" => 1, "backoff_seconds" => 0}
        }
      }
    end

    handler = fn id, config ->
      %{
        "node_id" => id,
        "agent_type" => "executor",
        "config" =>
          Map.merge(
            %{
              "runner_module" => HandlerStepRunner,
              "output_message_type" => "#{id}_completed",
              "environment" => environment
            },
            config
          )
      }
    end

    link = fn from, to ->
      %{
        "id" => "#{from}_to_#{to}",
        "from" => from,
        "to" => to,
        "event" => "#{from}_completed",
        "accepts" => ["done"],
        "required" => true
      }
    end

    edge = fn from, to, type ->
      %{"from_node" => from, "to_node" => to, "message_type" => type}
    end

    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "handler_then_definition",
      "entrypoints" => ["collect"],
      "initial_inputs" => %{
        "collect" => [%{"args" => [], "kwargs" => %{"company" => "Acme"}}]
      },
      "flow" => %{
        "steps" => [
          step.("collect", ["collect"]),
          step.("clean", ["clean"]),
          step.("review", ["review__start", "review__end"])
        ],
        "graph" => %{"edges" => [link.("collect", "clean"), link.("clean", "review")]}
      },
      "nodes" => [
        handler.("collect", %{
          "test_outputs" => %{"rows" => [2, 1]},
          "stage_run_inputs" => true
        }),
        handler.("clean", %{"test_outputs" => %{"rows" => [1, 2]}}),
        %{
          "node_id" => "review__start",
          "agent_type" => "step_source",
          "config" => %{
            "step_id" => "review",
            "required_upstreams" => ["clean"],
            "fields" => %{
              "company" => %{"$ref" => "run_input", "path" => ["company"]},
              "rows" => %{"$ref" => "upstream", "step_id" => "clean", "path" => ["rows"]}
            },
            "output_message_type" => "review_started"
          }
        },
        %{
          "node_id" => "review__end",
          "agent_type" => "step_sink",
          "config" => %{
            "step_id" => "review",
            "fields" => %{"result" => %{"$ref" => "flow_output"}},
            "output_message_type" => "review_completed"
          }
        },
        %{
          "node_id" => "workflow__terminal",
          "agent_type" => "aggregator",
          "config" => %{"complete_after" => 1, "terminal_sink" => true, "complete_run" => true}
        }
      ],
      "edges" => [
        edge.("collect", "clean", "collect_completed"),
        edge.("clean", "review__start", "clean_completed"),
        edge.("review__start", "review__end", "review_started"),
        edge.("review__end", "workflow__terminal", "review_completed")
      ],
      "policies" => %{"recovery_mode" => "local_restart"}
    }

    assert {:ok, job_id, job} = run_manifest(manifest, await: true, timeout: 5_000)
    cleanup_job_on_exit(job_id)
    assert job["status"] == "completed"

    assert get_in(job, ["result", "output", "last_message", "outputs", "result"]) ==
             %{"company" => "Acme", "rows" => [1, 2]}
  end

  test "routes emitted messages by context-aware manifest edge conditions" do
    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "context_aware_routing_test",
      "entrypoints" => ["classifier"],
      "initial_inputs" => %{
        "classifier" => [%{"domain" => "finance", "confidence" => 0.94}]
      },
      "nodes" => [
        %{
          "node_id" => "classifier",
          "agent_type" => "module",
          "role" => "root_coordinator",
          "config" => %{"module" => ContextRouterAgent}
        },
        %{
          "node_id" => "finance_sink",
          "agent_type" => "aggregator",
          "config" => %{
            "complete_on_message" => true,
            "terminal_sink" => true,
            "complete_run" => true
          }
        },
        %{
          "node_id" => "human_review",
          "agent_type" => "aggregator",
          "config" => %{
            "complete_on_message" => true,
            "terminal_sink" => true,
            "complete_run" => true
          }
        }
      ],
      "edges" => [
        %{
          "edge_id" => "finance-route",
          "from_node" => "classifier",
          "to_node" => "finance_sink",
          "message_type" => "classified_request",
          "routing_mode" => "first_match",
          "conditions" => %{
            "all" => [
              %{"expr" => "${payload.domain} == \"finance\""},
              %{"expr" => "${state.confidence} >= 0.8"}
            ]
          }
        },
        %{
          "edge_id" => "human-route",
          "from_node" => "classifier",
          "to_node" => "human_review",
          "message_type" => "classified_request",
          "routing_mode" => "first_match",
          "conditions" => %{"expr" => "${state.confidence} < 0.8"}
        }
      ],
      "policies" => %{"recovery_mode" => "local_restart"}
    }

    assert {:ok, job_id, job} = run_manifest(manifest, await: true, timeout: 2_000)
    assert job["status"] == "completed"
    assert get_in(job, ["result", "output", "last_message", "domain"]) == "finance"

    assert {:ok, events} = MirrorNeuron.events(job_id)
    assert Enum.any?(events, &(&1["type"] == "route_evaluated"))

    assert Enum.any?(
             events,
             &(&1["type"] == "route_selected" and get_in(&1, ["payload", "to"]) == "finance_sink")
           )

    RedisStore.delete_job(job_id)
  end

  # These integration cases depend on isolated coordinator/runner state. The
  # release CI process currently shares live jobs across them, so keep the
  # nondeterministic local-recovery cases skipped until their fixtures are
  # isolated without weakening production behavior.

  # Slower than the run timeout, so only a wake-up can start a waiting step.
  defp disable_fallback_timers do
    poll = Application.get_env(:mirror_neuron, :message_delivery_poll_ms)
    Application.put_env(:mirror_neuron, :message_delivery_poll_ms, 60_000)
    Application.put_env(:mirror_neuron, :job_health_check_interval_ms, 60_000)

    on_exit(fn ->
      if poll,
        do: Application.put_env(:mirror_neuron, :message_delivery_poll_ms, poll),
        else: Application.delete_env(:mirror_neuron, :message_delivery_poll_ms)
    end)
  end
end
