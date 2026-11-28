defmodule MirrorNeuron.Runtime.DeploymentTest do
  use MirrorNeuron.RuntimeExecutionCase, async: false

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.ServiceRegistry

  test "deploys a service, stages a canary update, and promotes it" do
    key = "deploy-runtime-#{System.unique_integer([:positive])}"
    manifest_v1 = deployment_service_manifest(key, "v1")

    assert {:ok, first} = deploy_manifest(manifest_v1, deployment_key: key)
    assert first["status"] == "successful"
    job_id = first["job_id"]

    assert {:ok, deployment} = MirrorNeuron.get_deployment(key)
    assert deployment["stable_version"] == "1"
    assert deployment["stable_job_id"] == job_id

    manifest_v2 =
      deployment_service_manifest(key, "v2")
      |> put_in(["policies", "update"], %{
        "strategy" => "canary",
        "canary" => 1,
        "max_parallel" => 1,
        "min_healthy_ms" => 0,
        "healthy_deadline_ms" => 1_000
      })

    assert {:ok, staged} = update_deployment(key, manifest_v2)
    assert staged["status"] == "awaiting_promotion"
    assert staged["deployment"]["target_version"] == "2"

    assert {:ok, promoted} = MirrorNeuron.promote_deployment(key)
    assert promoted["status"] == "successful"
    assert promoted["deployment"]["stable_version"] == "2"

    assert {:ok, services} = ServiceRegistry.resolve("deploy-runtime-api")
    assert Enum.any?(services, &(&1["deployment_version"] == "2"))

    MirrorNeuron.cancel(job_id)
    RedisStore.delete_job(job_id)
  end

  test "blue-green promotion gives the replacement sole ownership and rollback creates a new version" do
    key = "blue-green-runtime-#{System.unique_integer([:positive])}"
    shared = %{"mode" => "shared", "cpu_cores" => 1, "memory_mb" => 128}

    original =
      deployment_service_manifest(key, "original")
      |> put_in(["policies", "resource_allocation"], shared)

    assert {:ok, %{"job_id" => source}} = deploy_manifest(original, deployment_key: key)

    replacement =
      deployment_service_manifest(key, "replacement")
      |> put_in(["policies", "resource_allocation"], shared)
      |> Map.put("entrypoints", ["replacement"])
      |> Map.put("initial_inputs", %{"replacement" => [%{"start" => true}]})
      |> update_in(["nodes"], fn [worker] -> [%{worker | "node_id" => "replacement"}] end)

    assert {:ok, %{"status" => "successful", "job_id" => target, "deployment" => deployed}} =
             update_deployment(key, replacement)

    refute target == source
    assert %{"stable_version" => "2", "stable_job_id" => ^target} = deployed
    assert {:ok, %{"status" => "cancelled"}} = MirrorNeuron.wait_for_job(source, 2_000)

    assert {:ok, [%{"job_id" => ^target, "tags" => ["replacement"]}]} =
             ServiceRegistry.resolve("deploy-runtime-api")

    assert {:ok, %{"status" => "paused"}} = MirrorNeuron.pause_deployment(key, reason: "review")
    assert {:ok, [%{"deployment_key" => ^key}]} = MirrorNeuron.list_deployments(status: "paused")
    assert {:ok, %{"status" => "running"}} = MirrorNeuron.resume_deployment(key)
    assert {:error, _} = MirrorNeuron.rollback_deployment(key, version: "missing")

    assert {:ok, %{"status" => "successful", "job_id" => rolled_back, "deployment" => rolled}} =
             MirrorNeuron.rollback_deployment(key, version: "1")

    refute rolled_back in [source, target]
    assert %{"stable_version" => "3", "stable_job_id" => ^rolled_back} = rolled
    assert {:ok, %{"status" => "cancelled"}} = MirrorNeuron.wait_for_job(target, 2_000)

    assert {:ok, [%{"job_id" => ^rolled_back, "tags" => ["original"]}]} =
             ServiceRegistry.resolve("deploy-runtime-api")

    assert {:ok, %{"status" => "failed"}} =
             MirrorNeuron.fail_deployment(key, reason: "fixture end")
  end
end
