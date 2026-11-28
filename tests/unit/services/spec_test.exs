defmodule MirrorNeuron.ServiceSpecTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.ServiceSpec

  test "resolves an agent service port from its scheduler allocation" do
    node = %{
      node_id: "mcp_server",
      config: %{"environment" => %{"EXISTING" => "value"}},
      services: [
        %{
          "name" => "mn-job-collaboration",
          "port" => "${env.MN_PORT_MCP_COLLABORATION}",
          "meta" => %{
            "job_id" => "${env.MN_JOB_ID}",
            "run_id" => "${env.MN_RUN_ID}"
          },
          "checks" => [
            %{
              "name" => "tcp-ready",
              "type" => "tcp",
              "port" => "${service.port}"
            }
          ]
        }
      ]
    }

    [service] =
      ServiceSpec.service_instances_for_agent(
        %{services: [], nodes: [node]},
        "job-1",
        node,
        "runtime@local",
        env: %{"MN_JOB_ID" => "stable-job-1", "MN_RUN_ID" => "run-1"},
        allocation: %{
          "ports" => [
            %{"label" => "mcp-collaboration", "port" => 49_152, "protocol" => "http"}
          ]
        }
      )

    assert service["port"] == 49_152
    assert get_in(service, ["checks", Access.at(0), "port"]) == "49152"
    assert service["job_id"] == "job-1"
    assert service["agent_id"] == "mcp_server"
    assert service["meta"]["job_id"] == "stable-job-1"
    assert service["meta"]["run_id"] == "run-1"
  end

  test "normalizing requirements preserves explicit origin and allows unspecified origin" do
    [implicit, explicit, optional] =
      ServiceSpec.normalize_required_services([
        "search",
        %{name: "search", origin: "external", tags: "documents"},
        %{name: "archive", required: false}
      ])

    [internal] = ServiceSpec.normalize_services(["search"])

    [external] =
      ServiceSpec.normalize_services(%{
        name: "search",
        origin: "external",
        tags: [:documents, :ready]
      })

    assert ServiceSpec.required?(implicit)
    refute ServiceSpec.required?(optional)
    assert ServiceSpec.match_requirement?(internal, implicit)
    assert ServiceSpec.match_requirement?(external, implicit)
    refute ServiceSpec.match_requirement?(internal, explicit)
    assert ServiceSpec.match_requirement?(external, explicit)
    assert ServiceSpec.service_names([implicit, optional, %{}]) == ["search", "archive"]
  end

  test "validation identifies malformed declarations and their exact service or check path" do
    invalid = %{
      services: [
        false,
        %{
          "name" => "bad name",
          "origin" => "other",
          "provider" => "other",
          "port" => "invalid",
          "tags" => "not a list",
          "meta" => "not a map"
        }
      ],
      required_services: [%{"name" => "dep", "required" => "yes", "checks" => %{"type" => "tcp"}}],
      nodes: [
        %{
          node_id: "worker",
          services: [
            %{
              "name" => "ready",
              "checks" => [
                %{
                  "type" => "grpc",
                  "port" => "65536",
                  "timeout_ms" => "0",
                  "interval_ms" => "invalid",
                  "failures_before_critical" => true
                },
                %{"type" => "script", "command" => []},
                %{"type" => "script", "command" => ""},
                %{"type" => "unsupported"},
                true
              ]
            }
          ],
          requires_services: "not a list"
        }
      ]
    }

    errors = ServiceSpec.validate_manifest(invalid)

    assert Enum.sort(errors) ==
             Enum.sort([
               "services.0 must be an object",
               "services.1.name must be a service name",
               "services.1.provider must be mirror_neuron",
               "services.1.origin must be internal or external",
               "services.1.port must be 1..65535 or a template",
               "services.1.tags must be a list",
               "services.1.meta must be an object",
               "required_services.0.required must be a boolean",
               "required_services.0.checks must be a list",
               "nodes.worker.services.0.checks.0.port must be 1..65535 or a template",
               "nodes.worker.services.0.checks.0.timeout_ms must be positive",
               "nodes.worker.services.0.checks.0.interval_ms must be positive",
               "nodes.worker.services.0.checks.0.failures_before_critical must be positive",
               "nodes.worker.services.0.checks.1.command must be a safe command string or list",
               "nodes.worker.services.0.checks.2.command must be a safe command string or list",
               "nodes.worker.services.0.checks.3.type must be http, tcp, script, or grpc",
               "nodes.worker.services.0.checks.4 must be an object",
               "nodes.worker.requires_services must be a list"
             ])
  end
end
