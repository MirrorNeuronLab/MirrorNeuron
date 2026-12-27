defmodule MirrorNeuron.Grpc.JobProjectionTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Grpc.JobProjection

  test "only explicit definition reads include locked third-party files" do
    record = %{"type" => "agent_skill", "name" => "example", "integrations" => ["slack"]}
    lock = %{"agent_skills" => %{"example" => %{"files" => %{"SKILL.md" => "private bundle"}}}}

    definition = %{
      "manifest" => %{"skill_dependencies" => [record], "metadata" => %{"mn_third_party" => lock}}
    }

    detail = JobProjection.detail(definition)
    assert detail["third_party_dependencies"] == [record]
    refute Map.has_key?(detail["workflow_definition"], "third_party_lock")

    assert JobProjection.detail(definition, true)["workflow_definition"]["third_party_lock"] ==
             lock
  end

  test "run projections expose manifest blueprint identity independently of graph and run IDs" do
    for status <- ~w(pending running paused completed cancelled) do
      record = %{
        "job_id" => "run_co-3ec70d6e",
        "stable_job_id" => "job_co-80c6315f",
        "graph_id" => "camera-workflow",
        "status" => status,
        "manifest" => %{"metadata" => %{"blueprint_id" => "cctv_operator"}}
      }

      run = JobProjection.run(record)
      assert run["blueprint_id"] == "cctv_operator"
      assert run["job_id"] == "job_co-80c6315f"
      assert run["run_id"] == "run_co-3ec70d6e"
      assert JobProjection.run(record, "explicit-run")["blueprint_id"] == "cctv_operator"
      refute Map.has_key?(run, "manifest")
    end
  end

  test "jobs and runs say whether they are air-gapped" do
    for {metadata, expected} <- [
          {%{"mn_air_gapped" => true}, true},
          {%{"mn_air_gapped" => "true"}, false},
          {%{}, false}
        ] do
      record = %{"job_id" => "job-1", "manifest" => %{"metadata" => metadata}}
      assert JobProjection.run(record)["air_gapped"] == expected
      assert JobProjection.summary(record)["air_gapped"] == expected
      assert JobProjection.detail(record)["air_gapped"] == expected
    end

    assert JobProjection.run(%{"job_id" => "run-1"})["air_gapped"] == false
  end

  test "runs without explicit blueprint metadata use the same graph identity as their Job" do
    assert JobProjection.run(%{"job_id" => "run-1", "graph_id" => "workflow"})["blueprint_id"] ==
             "workflow"
  end

  test "job detail exposes only the installed public MCP contract before a run" do
    declaration = %{
      "profile" => "mn.mcp.supervision.v1",
      "manual" => "@/knowledge/user_manual.md",
      "manual_content" => "# Installed manual",
      "manual_sha256" => String.duplicate("a", 64),
      "tools" => %{},
      "private_environment" => %{"TOKEN" => "must-not-leak"}
    }

    definition = %{"job_id" => "job-mcp", "manifest" => %{"mcp" => declaration}}
    detail = JobProjection.detail(definition)
    assert detail["mcp"]["manual_content"] == "# Installed manual"
    refute Map.has_key?(detail["mcp"], "private_environment")
    refute Map.has_key?(JobProjection.summary(definition), "mcp")
  end

  test "job responses reference archived bundles without echoing manifests" do
    definition = %{
      "job_id" => "job-1",
      "revision" => 7,
      "graph_id" => "large-workflow",
      "job_name" => "Large workflow",
      "status" => "active",
      "data_generation" => 1,
      "manifest" => %{"flow" => String.duplicate("x", 4_500_000)},
      "data_dir" => "/private/job-data/job-1",
      "resolved_configuration" => %{"mode" => "safe"},
      "run_ids" => ["run-1", "run-2"],
      "schedule_ids" => ["schedule-1"],
      "bundle_ref" => %{
        "bundle_fingerprint" => String.duplicate("a", 64),
        "bundle_storage" => "shared",
        "bundle_bytes" => 5_000_000,
        "cache_path" => "/private/shared/bundles/fingerprint",
        "job_path" => "/private/request/bundle",
        "manifest_path" => "/private/request/bundle/manifest.json"
      }
    }

    summary = JobProjection.summary(definition)
    detail = JobProjection.detail(definition)

    for projected <- [summary, detail] do
      refute Map.has_key?(projected, "manifest")
      refute Map.has_key?(projected, "data_dir")
      refute Map.has_key?(projected, "run_ids")
      refute Map.has_key?(projected["bundle_ref"], "cache_path")
      refute Map.has_key?(projected["bundle_ref"], "job_path")
      refute Map.has_key?(projected["bundle_ref"], "manifest_path")
      assert projected["revision"] == 7
      assert projected["run_count"] == 2
      assert projected["schedule_count"] == 1
      assert byte_size(Jason.encode!(projected)) < 10_000
    end

    assert detail["resolved_configuration"] == %{"mode" => "safe"}
    assert detail["recent_run_ids"] == ["run-2", "run-1"]
    refute Map.has_key?(summary, "resolved_configuration")
  end

  test "run and schedule responses omit their archived manifests and histories" do
    large_manifest = %{"flow" => String.duplicate("x", 4_500_000)}

    run =
      JobProjection.run(%{
        "job_id" => "run-1",
        "stable_job_id" => "job-1",
        "status" => "running",
        "attempt" => 2,
        "manifest" => large_manifest,
        "workflow_state" => %{"output" => String.duplicate("y", 1_000_000)},
        "manifest_ref" => %{
          "bundle_fingerprint" => String.duplicate("b", 64),
          "cache_path" => "/private/cache"
        }
      })

    schedule =
      JobProjection.schedule(%{
        "schedule_id" => "schedule-1",
        "job_id" => "job-1",
        "status" => "active",
        "manifest" => large_manifest,
        "dispatches" => [%{"run_id" => "run-1"}],
        "active_run_ids" => ["run-1"],
        "bundle_ref" => %{
          "bundle_fingerprint" => String.duplicate("c", 64),
          "job_path" => "/private/request"
        }
      })

    assert run["job_id"] == "job-1"
    assert run["run_id"] == "run-1"
    assert run["attempt_id"] == "run-1:2"
    refute Map.has_key?(run, "manifest")
    refute Map.has_key?(run, "workflow_state")
    refute Map.has_key?(run["manifest_ref"], "cache_path")

    assert schedule["dispatch_count"] == 1
    assert schedule["active_run_count"] == 1
    refute Map.has_key?(schedule, "manifest")
    refute Map.has_key?(schedule, "dispatches")
    refute Map.has_key?(schedule["bundle_ref"], "job_path")

    assert byte_size(Jason.encode!(run)) < 10_000
    assert byte_size(Jason.encode!(schedule)) < 10_000
  end

  test "only a failed run's detail says why it failed" do
    error = %{
      "schema_version" => "mn.error.v1",
      "code" => "runtime.service.delivery_exhausted",
      "desc" => "Command exited with code 7"
    }

    record = %{
      "job_id" => "run-1",
      "stable_job_id" => "job-1",
      "status" => "failed",
      "result" => %{"status" => "failed", "error" => error, "output" => "private output"}
    }

    detail = JobProjection.run_detail(record, "run-1")
    assert detail["failure"] == error
    refute Map.has_key?(detail, "result")
    refute Map.has_key?(JobProjection.run_record(record), "failure")

    for status <- ~w(completed cancelled) do
      detail = JobProjection.run_detail(%{record | "status" => status}, "run-1")
      refute Map.has_key?(detail, "failure")
    end

    for result <- [nil, %{}, %{"error" => nil}] do
      refute Map.has_key?(
               JobProjection.run_detail(%{record | "result" => result}, "run-1"),
               "failure"
             )
    end
  end

  test "job detail exposes bounded native ownership without cleanup capabilities" do
    detail =
      JobProjection.detail(%{
        "job_id" => "job-native",
        "manifest" => %{
          "metadata" => %{
            "mn_native_resources" => %{
              "version" => 1,
              "submission_id" => "submission-current",
              "resources" => [
                %{
                  "kind" => "docker_compose",
                  "scope" => "definition",
                  "external_id" => "mn-compose-current",
                  "owner_node" => "runtime@127.0.0.1",
                  "submission_id" => "submission-current",
                  "cleanup" => %{"compose_file" => "/private/compose.yaml"}
                }
              ]
            }
          }
        }
      })

    assert detail["native_resource_ownership"] == %{
             "version" => 1,
             "submission_id" => "submission-current",
             "resources" => [
               %{
                 "kind" => "docker_compose",
                 "scope" => "definition",
                 "external_id" => "mn-compose-current",
                 "owner_node" => "runtime@127.0.0.1",
                 "submission_id" => "submission-current"
               }
             ]
           }

    refute Map.has_key?(
             hd(detail["native_resource_ownership"]["resources"]),
             "cleanup"
           )
  end

  test "run data reference binds the physical output identity without private paths" do
    record = %{
      "job_id" => "public-run",
      "stable_job_id" => "job-1",
      "status" => "running",
      "manifest" => %{
        "metadata" => %{
          "mn_storage" => %{
            "submission_id" => "job-1-def-abc",
            "submission_path" => "/private/shared/submissions/job-1-def-abc"
          }
        }
      },
      "workflow_state" => %{"run_id" => "physical-run", "steps" => %{"private" => "content"}}
    }

    assert JobProjection.run(record)["run_data_ref"] == %{
             "storage" => "syncthing",
             "submission_id" => "job-1-def-abc",
             "run_id" => "physical-run"
           }

    active =
      record |> Map.put("workflow_state", nil) |> Map.put("workflow_run_id", "physical-run")

    assert JobProjection.run(active)["run_data_ref"] == JobProjection.run(record)["run_data_ref"]

    for invalid <- [nil, "../other", "/private/path", "..", String.duplicate("x", 221)] do
      refute Map.has_key?(
               JobProjection.run(
                 put_in(record, ["manifest", "metadata", "mn_storage", "submission_id"], invalid)
               ),
               "run_data_ref"
             )
    end

    refute Map.has_key?(
             JobProjection.run(put_in(record, ["workflow_state", "run_id"], "../other")),
             "run_data_ref"
           )
  end

  test "job projections expose only sanitized response service lifecycle state" do
    definition = %{
      "job_id" => "job-response-1",
      "status" => "active",
      "manifest" => %{"response_service" => %{"enabled" => true}},
      "response_service" => %{
        "state" => "ready",
        "ready_at" => "2026-08-20T10:00:00Z",
        "endpoint" => "http://127.0.0.1:9999/private",
        "token" => "secret",
        "safe_error_code" => nil
      }
    }

    projected = JobProjection.detail(definition)

    assert projected["response_service"]["state"] in ~w(starting ready)
    refute Map.has_key?(projected["response_service"], "endpoint")
    refute Map.has_key?(projected["response_service"], "token")

    disabled = JobProjection.detail(%{"job_id" => "job-disabled"})
    assert disabled["response_service"] == %{"state" => "disabled"}
  end

  test "job response workers ignore transient transport messages" do
    assert {:noreply, %{}} =
             MirrorNeuron.Runtime.JobResponse.handle_info(
               {:gun_down, self(), make_ref(), :closed, []},
               %{}
             )
  end

  test "definitions without native services retain a reconciliation token" do
    detail =
      JobProjection.detail(%{
        "job_id" => "job-without-services",
        "manifest" => %{
          "metadata" => %{
            "mn_native_resources" => %{
              "version" => 1,
              "submission_id" => "submission-empty",
              "resources" => []
            }
          }
        }
      })

    assert detail["native_resource_ownership"]["submission_id"] == "submission-empty"
    assert detail["native_resource_ownership"]["resources"] == []
  end

  test "job detail exposes only declared workflow shape and agent identity" do
    detail =
      JobProjection.detail(%{
        "job_id" => "job-1",
        "manifest" => %{
          "workflow" => %{
            "workflow_id" => "flow-1",
            "steps" => [%{"id" => "prepare", "label" => "Prepare", "secret" => "hidden"}],
            "edges" => [%{"from" => "prepare", "to" => "finish", "payload" => "hidden"}]
          },
          "runtime" => %{
            "bindings" => %{
              "prepare" => %{
                "workers" => [
                  %{"id" => "agent-1", "role" => "research", "env" => %{"KEY" => "secret"}}
                ]
              }
            }
          }
        }
      })

    shape = detail["workflow_definition"]
    assert shape["workflow"]["steps"] == [%{"id" => "prepare", "label" => "Prepare"}]
    assert shape["workflow"]["edges"] == [%{"from" => "prepare", "to" => "finish"}]

    assert shape["runtime"]["bindings"]["prepare"]["workers"] == [
             %{"id" => "agent-1", "role" => "research"}
           ]

    refute Map.has_key?(detail, "manifest")
  end

  test "service startup contract survives the public projection without private fields" do
    shape =
      MirrorNeuron.Grpc.JobWorkflowProjection.from_definition(%{
        "manifest" => %{
          "workflow" => %{
            "steps" => [],
            "service_lifecycle" => %{
              "schema_version" => "mn.service.workflow.v1",
              "phases" => %{"serve" => "service", "archive" => "shutdown"},
              "service_steps" => ["serve"],
              "auxiliary_services" => ["control"],
              "private" => "hidden"
            }
          }
        }
      })

    contract = shape["workflow"]["service_lifecycle"]
    assert contract["phases"] == %{"serve" => "service", "archive" => "shutdown"}
    assert contract["auxiliary_services"] == ["control"]
    refute Map.has_key?(contract, "private")
  end
end
