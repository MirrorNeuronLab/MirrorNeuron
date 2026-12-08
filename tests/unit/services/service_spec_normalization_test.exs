defmodule MirrorNeuron.ServiceSpecNormalizationTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.ServiceSpec

  test "normalizes service declarations of every accepted shape" do
    assert ServiceSpec.normalize_services(nil) == []
    assert ServiceSpec.normalize_services("raw") == "raw"
    assert [%{"name" => "db", "origin" => "internal"}] = ServiceSpec.normalize_services(["db"])
    assert [%{"name" => "db"}] = ServiceSpec.normalize_services(%{name: "db"})
    assert ServiceSpec.normalize_services([1]) == [%{}]
  end

  test "normalizes requirements without inventing an origin" do
    assert ServiceSpec.normalize_required_services(nil) == []
    assert ServiceSpec.normalize_required_services(5) == 5

    assert [requirement] = ServiceSpec.normalize_required_services(%{"name" => "db"})
    assert requirement["required"]
    refute Map.has_key?(requirement, "origin")

    assert [%{"origin" => "external"}] =
             ServiceSpec.normalize_requires_services(%{"name" => "db", "origin" => "external"})

    assert [%{"name" => "db"}] = ServiceSpec.normalize_requires_services(["db"])
    assert ServiceSpec.normalize_required_services([7]) == [%{"required" => true}]
    assert ServiceSpec.normalize_requires_services(nil) == []
    assert ServiceSpec.normalize_requires_services("db") == []
  end

  test "normalizes health checks" do
    assert [%{"type" => "http", "timeout_ms" => 2_000}] =
             ServiceSpec.normalize_checks(%{"type" => "HTTP"})

    assert [%{"type" => "tcp"}] = ServiceSpec.normalize_checks([:bad])
    assert ServiceSpec.normalize_checks(nil) == []
    assert ServiceSpec.normalize_checks("bad") == "bad"
  end

  test "reports invalid services, requirements and checks" do
    manifest = %{
      services: [
        %{
          "name" => "web",
          "port" => "eighty",
          "checks" => [
            %{"type" => "tcp", "port" => 70_000, "timeout_ms" => "0", "interval_ms" => :x},
            %{"type" => "script", "command" => "run; rm", "failures_before_critical" => "a"},
            %{"type" => "script", "command" => []},
            %{"type" => "script", "command" => 1},
            "bad"
          ]
        },
        %{"name" => "ok", "port" => %{}, "checks" => "none"},
        "bad"
      ],
      required_services: "db",
      nodes: []
    }

    errors = ServiceSpec.validate_manifest(manifest)

    for expected <- [
          "services.0.port must be 1..65535 or a template",
          "services.0.checks.0.port must be 1..65535 or a template",
          "services.0.checks.0.timeout_ms must be positive",
          "services.0.checks.0.interval_ms must be positive",
          "services.0.checks.1.command must be a safe command string or list",
          "services.0.checks.1.failures_before_critical must be positive",
          "services.0.checks.2.command must be a safe command string or list",
          "services.0.checks.3.command must be a safe command string or list",
          "services.0.checks.4 must be an object",
          "services.1.port must be 1..65535 or a template",
          "services.1.checks must be a list",
          "services.2 must be an object",
          "required_services must be a list"
        ] do
      assert expected in errors
    end
  end

  test "resolves job services from the blueprint config in the node environment" do
    manifest = %{
      graph_id: "graph",
      services: [
        %{"name" => "api", "port" => "${config.port}", "meta" => %{"job" => "${job_id}"}}
      ],
      nodes: [
        %{config: %{}},
        %{config: %{"environment" => %{"MN_BLUEPRINT_CONFIG_JSON" => ~s({"port": 8080})}}}
      ]
    }

    assert [service] = ServiceSpec.service_instances_for_job(manifest, "job-1")
    assert service["port"] == 8080
    assert service["meta"] == %{"job" => "job-1"}
    assert service["id"] == "job-1:job:api"
    assert service["status"] == "passing"
  end

  test "resolves agent services against the target node" do
    node = %{
      node_id: "worker-1",
      config: %{"environment" => %{"HOST" => "db.internal"}},
      services: [%{"name" => "db", "address" => "${env.HOST}", "missing" => "${env.NOPE}"}]
    }

    assert [service] =
             ServiceSpec.service_instances_for_agent(%{}, "job-1", node, "node@host")

    assert service["address"] == "db.internal"
    assert service["missing"] == ""
    assert service["node"] == "node@host"
    assert service["source_agent_id"] == "worker-1"
  end

  test "matches requirements by name, tags and origin" do
    service = %{"name" => "db", "tags" => ["primary", "eu"], "origin" => "internal"}

    assert ServiceSpec.match_requirement?(service, %{"name" => "db"})
    assert ServiceSpec.match_requirement?(service, %{"name" => "db", "tags" => "eu"})
    refute ServiceSpec.match_requirement?(service, %{"name" => "db", "tags" => ["us"]})
    refute ServiceSpec.match_requirement?(service, %{"name" => "db", "origin" => "external"})
    assert ServiceSpec.service_names([%{"name" => :db}, %{}]) == ["db"]
    assert ServiceSpec.required?(%{})
    refute ServiceSpec.required?(%{required: false})
  end
end
