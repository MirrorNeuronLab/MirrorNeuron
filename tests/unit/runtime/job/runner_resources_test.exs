defmodule MirrorNeuron.Runtime.RunnerResourcesTest do
  use ExUnit.Case, async: false

  defmodule LocalNodeAdapter do
    def self, do: :local@node
    def list, do: []

    def rpc_call(_node, module, function, args, _timeout),
      do: apply(module, function, args)
  end

  alias MirrorNeuron.Runtime.RunnerResources
  alias MirrorNeuron.Persistence.RedisStore

  alias Mirrorneuron.Cluster.V1.{
    CleanupDockerComposeResponse,
    CleanupDockerWorkerResponse,
    SetResourceResponse
  }

  @client_keys [
    :native_sdk_grpc_cleanup_docker_compose_client,
    :native_sdk_grpc_cleanup_docker_worker_client,
    :native_sdk_grpc_native_resource_client
  ]

  setup do
    previous_target = System.get_env("MN_NATIVE_SDK_GRPC_TARGET")
    previous_clients = Map.new(@client_keys, &{&1, Application.get_env(:mirror_neuron, &1)})
    previous_node_adapter = Application.get_env(:mirror_neuron, :cluster_node_adapter)
    parent = self()

    System.put_env("MN_NATIVE_SDK_GRPC_TARGET", "127.0.0.1:55052")
    Application.put_env(:mirror_neuron, :cluster_node_adapter, LocalNodeAdapter)

    Application.put_env(
      :mirror_neuron,
      :native_sdk_grpc_cleanup_docker_worker_client,
      fn _target, request, _timeout ->
        send(parent, {:docker_worker_cleanup, request})

        {:ok,
         %CleanupDockerWorkerResponse{
           result_json: ~s({"removed":1,"errors":[]}),
           version: 1
         }}
      end
    )

    Application.put_env(
      :mirror_neuron,
      :native_sdk_grpc_native_resource_client,
      fn _target, request, _timeout ->
        send(parent, {:native_resource_cleanup, Jason.decode!(request.resource_json)})

        {:ok,
         %SetResourceResponse{
           resource_json: ~s({"removed_count":0,"errors":[]}),
           version: 1
         }}
      end
    )

    Application.put_env(
      :mirror_neuron,
      :native_sdk_grpc_cleanup_docker_compose_client,
      fn _target, request, _timeout ->
        send(parent, {:docker_compose_cleanup, request})

        {:ok,
         %CleanupDockerComposeResponse{
           result_json: ~s({"removed":["mn-compose-run"],"errors":[]}),
           version: 1
         }}
      end
    )

    on_exit(fn ->
      if previous_target,
        do: System.put_env("MN_NATIVE_SDK_GRPC_TARGET", previous_target),
        else: System.delete_env("MN_NATIVE_SDK_GRPC_TARGET")

      Enum.each(previous_clients, fn {key, value} ->
        if is_nil(value),
          do: Application.delete_env(:mirror_neuron, key),
          else: Application.put_env(:mirror_neuron, key, value)
      end)

      if is_nil(previous_node_adapter),
        do: Application.delete_env(:mirror_neuron, :cluster_node_adapter),
        else:
          Application.put_env(
            :mirror_neuron,
            :cluster_node_adapter,
            previous_node_adapter
          )
    end)
  end

  test "DockerWorker cleanup uses the native SDK for a persisted run" do
    job = %{
      "manifest" => %{
        "metadata" => %{"mn_docker_workers" => %{"submission_id" => "submission-run"}}
      }
    }

    assert RunnerResources.docker_worker?(job)
    assert :ok = RunnerResources.cleanup_docker_worker("run-docker-worker")

    assert_receive {:docker_worker_cleanup, request}
    assert request.job_id == "run-docker-worker"
    assert request.submission_id == ""
  end

  test "terminal model cleanup uses only the physical run identity" do
    assert :ok = RunnerResources.release_run_models("physical-run")
    assert_receive {:native_resource_cleanup, request}
    assert request["operation"] == "release_run_models"
    assert request["run_id"] == "physical-run"
    refute Map.has_key?(request, "job_id")
  end

  test "model cleanup forwards the attempt without changing its run identity" do
    assert :ok = RunnerResources.release_run_models("run", "run:2")
    assert_receive {:native_resource_cleanup, request}
    assert request["run_id"] == "run"
    assert request["attempt_id"] == "run:2"
    assert request["operation"] == "release_run_models"
  end

  test "skill cleanup names the run and its attempt" do
    assert :ok = RunnerResources.release_run_skills("run", "run:2")
    assert_receive {:native_resource_cleanup, request}
    assert request["operation"] == "release_run_skills"
    assert {request["run_id"], request["attempt_id"]} == {"run", "run:2"}
    assert {:error, :invalid_run_id} = RunnerResources.release_run_skills("")
  end

  test "unload failure does not prevent cleanup of other native resources" do
    parent = self()

    Application.put_env(
      :mirror_neuron,
      :native_sdk_grpc_native_resource_client,
      fn _target, request, _timeout ->
        attrs = Jason.decode!(request.resource_json)
        send(parent, {:cleanup_operation, attrs["operation"]})
        errors = if attrs["operation"] == "release_run_models", do: ["model busy"], else: []

        {:ok,
         %SetResourceResponse{
           resource_json: Jason.encode!(%{"removed_count" => 0, "errors" => errors}),
           version: 1
         }}
      end
    )

    assert {:ok, _result} = RunnerResources.cleanup_native_resources_with_result("run-busy")
    assert_receive {:cleanup_operation, "release_run_models"}
    assert_receive {:cleanup_operation, "release_run_skills"}
    assert_receive {:cleanup_operation, "cleanup"}
  end

  test "unified cleanup uses the native resource registry boundary" do
    assert :ok = RunnerResources.cleanup_native_resources("run-native")

    assert_receive {:native_resource_cleanup,
                    %{
                      "kind" => "native_resource",
                      "operation" => "cleanup",
                      "job_id" => "run-native",
                      "run_id" => "run-native"
                    }}
  end

  test "unified cleanup exposes the registry result for migration-aware callers" do
    assert {:ok, %{"removed_count" => 0, "errors" => []}} =
             RunnerResources.cleanup_native_resources_with_result("run-native-result")

    assert_receive {:native_resource_cleanup,
                    %{
                      "kind" => "native_resource",
                      "operation" => "cleanup",
                      "job_id" => "run-native-result",
                      "run_id" => "run-native-result"
                    }}
  end

  test "unified cleanup never falls back to pre-registry DockerWorker metadata" do
    run_id = "legacy-worker-#{System.unique_integer([:positive])}"

    on_exit(fn -> RedisStore.delete_job(run_id) end)

    assert {:ok, _job} =
             RedisStore.persist_job(run_id, %{
               "job_id" => run_id,
               "status" => "completed",
               "manifest" => %{
                 "flow" => %{
                   "nodes" => [
                     %{
                       "config" => %{
                         "runner_module" => "MirrorNeuron.Runner.DockerWorker",
                         "docker_worker_container_name" => "mn-worker-legacy"
                       }
                     }
                   ]
                 }
               }
             })

    assert :ok = RunnerResources.cleanup_native_resources(run_id)
    refute_receive {:docker_worker_cleanup, _request}
  end

  test "registry-owned cleanup does not repeat legacy DockerWorker cleanup" do
    run_id = "registry-worker-#{System.unique_integer([:positive])}"

    on_exit(fn -> RedisStore.delete_job(run_id) end)

    assert {:ok, _job} =
             RedisStore.persist_job(run_id, %{
               "job_id" => run_id,
               "status" => "completed",
               "manifest" => %{
                 "metadata" => %{
                   "mn_docker_workers" => %{"submission_id" => "submission-registry"}
                 }
               }
             })

    Application.put_env(
      :mirror_neuron,
      :native_sdk_grpc_native_resource_client,
      fn _target, request, _timeout ->
        send(self(), {:native_resource_cleanup, Jason.decode!(request.resource_json)})

        {:ok,
         %SetResourceResponse{
           resource_json: ~s({"removed_count":1,"errors":[]}),
           version: 1
         }}
      end
    )

    assert :ok = RunnerResources.cleanup_native_resources(run_id)
    refute_receive {:docker_worker_cleanup, _request}
  end

  test "zero-match registry cleanup does not replay old stable-definition recipes" do
    job_id = "legacy-definition-#{System.unique_integer([:positive])}"

    on_exit(fn -> RedisStore.delete_job_definition(job_id) end)

    assert {:ok, _definition} =
             RedisStore.persist_job_definition(job_id, %{
               "job_id" => job_id,
               "status" => "active",
               "manifest" => %{
                 "flow" => %{
                   "nodes" => [
                     %{
                       "config" => %{
                         "runner_module" => "MirrorNeuron.Runner.DockerCompose",
                         "mn_docker_compose" => %{
                           "project_name" => "mn-compose-legacy-definition",
                           "context_path" => "/owned/context",
                           "compose_file" => "/owned/context/docker-compose.yaml",
                           "generated_env_file" => "/owned/context/project.env",
                           "services" => ["app"]
                         }
                       }
                     }
                   ]
                 }
               }
             })

    assert :ok = RunnerResources.cleanup_native_resources(job_id)
    refute_receive {:docker_compose_cleanup, _request}
  end

  test "exact external-id cleanup uses kind-scoped native resource selectors" do
    assert :ok =
             RunnerResources.cleanup_native_resource_external_ids(
               "docker_worker",
               ["mn-dw-retired"]
             )

    assert_receive {:native_resource_cleanup,
                    %{
                      "kind" => "native_resource",
                      "operation" => "cleanup",
                      "resource_kinds" => ["docker_worker"],
                      "external_ids" => ["mn-dw-retired"]
                    }}
  end

  test "retired cleanup preserves exact resources reused by the current revision" do
    retired = %{
      "metadata" => %{
        "mn_native_resources" => %{
          "resources" => [
            %{
              "kind" => "docker_worker",
              "external_id" => "mn-dw-reused"
            },
            %{
              "kind" => "docker_worker",
              "external_id" => "mn-dw-retired"
            }
          ]
        }
      }
    }

    current = %{
      "manifest" => %{
        "metadata" => %{
          "mn_native_resources" => %{
            "resources" => [
              %{
                "kind" => "docker_worker",
                "external_id" => "mn-dw-reused"
              }
            ]
          }
        }
      }
    }

    assert :ok = RunnerResources.cleanup_retired_native_resources(retired, current)

    assert_receive {:native_resource_cleanup,
                    %{
                      "resource_kinds" => ["docker_worker"],
                      "external_ids" => ["mn-dw-retired"]
                    }}
  end

  test "retired cleanup failures remain JSON-safe without exposing native diagnostics" do
    Application.put_env(
      :mirror_neuron,
      :native_sdk_grpc_native_resource_client,
      fn _target, _request, _timeout ->
        {:error, {:timeout, "private command and credential must-not-leak"}}
      end
    )

    retired = %{
      "metadata" => %{
        "mn_native_resources" => %{
          "resources" => [
            %{"kind" => "docker_worker", "external_id" => "owned-retired-worker"}
          ]
        }
      }
    }

    assert {:error, [failure]} =
             RunnerResources.cleanup_retired_native_resources(retired, %{})

    assert failure.reason == "native_resource_cleanup_failed"
    assert failure.external_ids == ["owned-retired-worker"]
    encoded = Jason.encode!(%{"resource_cleanup_errors" => [failure]})
    refute encoded =~ "must-not-leak"
    assert Jason.decode!(encoded)["resource_cleanup_errors"] |> length() == 1
  end

  test "Compose cleanup discovers projects from persisted manifest flow nodes" do
    job = %{
      "manifest" => %{
        "flow" => %{
          "nodes" => [
            %{
              "config" => %{
                "runner_module" => "MirrorNeuron.Runner.DockerCompose",
                "mn_docker_compose" => %{
                  "project_name" => "mn-compose-run",
                  "context_path" => "/owned/context",
                  "compose_file" => "/owned/context/docker-compose.yaml"
                }
              }
            }
          ]
        }
      }
    }

    refute RunnerResources.docker_worker?(job)
    assert :ok = RunnerResources.retire_prepared_services(job)

    assert_receive {:docker_compose_cleanup, request}
    assert [project_json] = request.projects_json
    assert Jason.decode!(project_json)["project_name"] == "mn-compose-run"
  end
end
