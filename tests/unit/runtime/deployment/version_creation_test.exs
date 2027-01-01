defmodule MirrorNeuron.Runtime.DeploymentController.VersionCreationTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.JobBundle
  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.DeploymentController.Creation
  alias MirrorNeuron.RuntimeFixtures.Manifests

  setup %{namespace: key} do
    manifest = Manifests.deployment_service_manifest(key, "original") |> Manifests.flow_manifest()
    assert {:ok, bundle} = JobBundle.load(manifest)

    deployment = %{
      "deployment_key" => key,
      "deployment_id" => "dep-" <> key,
      "stable_job_id" => "stable-" <> key,
      "current_job_id" => "current-" <> key,
      "stable_version" => "1",
      "events" => [%{"type" => "deployment_created"}]
    }

    %{deployment: deployment, bundle: bundle}
  end

  test "a no-op version preserves the stable execution and records the new revision", %{
    namespace: key,
    deployment: deployment,
    bundle: bundle
  } do
    stable = deployment["stable_job_id"]

    assert {:ok, _} =
             RedisStore.persist_job(stable, %{
               "job_id" => stable,
               "status" => "running",
               "manifest_ref" => %{"source" => "original"}
             })

    assert {:ok, %{"deployment" => next, "version" => version, "job_id" => ^stable}} =
             Creation.mark_noop_version(deployment, bundle, %{}, "2", %{"strategy" => "rolling"})

    assert next["stable_version"] == "2"
    assert next["target_version"] == "2"
    assert next["stable_job_id"] == stable

    assert [%{"type" => "deployment_created"}, %{"type" => "deployment_noop", "version" => "2"}] =
             next["events"]

    assert version["stable"] == true
    assert version["manifest_ref"] == %{"source" => "original"}
    assert version["job_id"] == stable
    assert {:ok, ^version} = RedisStore.fetch_job_version(key, "2")
    assert {:ok, ^next} = RedisStore.fetch_deployment_by_key(key)
  end

  test "a missing stable job leaves no new version or deployment record", %{
    namespace: key,
    deployment: deployment,
    bundle: bundle
  } do
    assert {:error, reason} = Creation.mark_noop_version(deployment, bundle, %{}, "2", %{})
    assert reason =~ deployment["stable_job_id"]
    assert {:error, _} = RedisStore.fetch_job_version(key, "2")
    assert {:error, _} = RedisStore.fetch_deployment_by_key(key)
  end
end
