defmodule MirrorNeuron.Runtime.DeploymentPolicyValidationTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Manifest
  alias MirrorNeuron.Runtime.DeploymentPolicy

  test "coerces string settings and replaces unusable ones with defaults" do
    policy =
      DeploymentPolicy.normalize(%{
        strategy: "Blue_Green",
        health_check: "agent-states",
        max_parallel: "3",
        canary: "many",
        auto_promote: "on",
        auto_revert: "off"
      })

    assert policy["strategy"] == "blue-green"
    assert policy["health_check"] == "agent_states"
    assert policy["max_parallel"] == 3
    assert policy["canary"] == 0
    assert policy["auto_promote"]
    refute policy["auto_revert"]

    fallback =
      DeploymentPolicy.normalize(%{"strategy" => 1, "health_check" => 2, "auto_revert" => "?"})

    assert fallback["strategy"] == "rolling"
    assert fallback["health_check"] == "checks"
    refute fallback["auto_revert"]
    assert DeploymentPolicy.normalize(nil)["strategy"] in DeploymentPolicy.supported_strategies()
  end

  test "lets overrides win over the manifest update policy" do
    manifest = struct(Manifest, policies: %{"update" => %{"strategy" => "canary"}})

    assert DeploymentPolicy.normalize(manifest, nil)["strategy"] == "canary"
    assert DeploymentPolicy.normalize(manifest, %{strategy: "rolling"})["strategy"] == "rolling"
  end

  test "chooses a deployment key by precedence" do
    manifest =
      struct(Manifest,
        graph_id: "graph",
        job_name: "name",
        metadata: %{},
        deployment: %{},
        policies: %{}
      )

    assert DeploymentPolicy.deployment_key(manifest, "override") == "override"
    assert DeploymentPolicy.deployment_key(manifest) == "name"
    assert DeploymentPolicy.deployment_key(%{manifest | job_name: nil}) == "graph"

    assert DeploymentPolicy.deployment_key(%{manifest | policies: %{"deployment_key" => "p"}}) ==
             "p"

    assert DeploymentPolicy.deployment_key(%{manifest | deployment: %{"key" => "d"}}) == "d"

    assert DeploymentPolicy.deployment_key(%{manifest | metadata: %{"deployment_key" => "m"}}) ==
             "m"
  end

  test "reports every invalid update setting" do
    manifest =
      struct(Manifest,
        deployment: %{"key" => "  "},
        policies: %{
          "update" => %{
            "strategy" => "canary",
            "health_check" => 5,
            "max_parallel" => -1,
            "healthy_deadline_ms" => 0,
            "auto_promote" => true,
            "auto_revert" => "yes"
          }
        }
      )

    errors = DeploymentPolicy.validate_manifest(manifest)

    assert "deployment.key must be a string" in errors
    assert "policies.update.health_check has unsupported value 5" in errors
    assert "policies.update.max_parallel must be a non-negative integer" in errors
    assert "policies.update.healthy_deadline_ms must be a positive integer" in errors
    assert "policies.update.auto_revert must be a boolean" in errors
    assert "policies.update.auto_promote requires canary > 0 for canary deployments" in errors
  end

  test "requires deployment and update policy to be objects" do
    manifest = struct(Manifest, deployment: "blue", policies: %{"update" => "fast"})

    assert DeploymentPolicy.validate_manifest(manifest) == [
             "deployment must be an object",
             "policies.update must be an object"
           ]
  end
end
