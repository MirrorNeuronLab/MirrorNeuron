defmodule MirrorNeuron.BlueprintValidation.DeclarationErrorsTest do
  use ExUnit.Case, async: true
  alias MirrorNeuron.{BlueprintValidation, JobBundle, Manifest, ServicePreflight}

  for {rule, code} <- [
        {"not an object", "manifest.input_validation.rule_type"},
        {%{"type" => "unknown"}, "manifest.input_validation.unsupported_type"},
        {%{"type" => "pattern", "pattern" => ".+"},
         "manifest.input_validation.pattern_path_missing"},
        {%{"type" => "pattern", "path" => "dataset"},
         "manifest.input_validation.pattern_missing"},
        {%{"type" => "command"}, "validator.bundle_root_missing"}
      ] do
    test "invalid input declaration reports #{code} before executing later validators" do
      bundle = %JobBundle{
        manifest: %Manifest{
          metadata: %{},
          nodes: [],
          input_validation: [
            unquote(Macro.escape(rule)),
            %{"type" => "unknown", "name" => "later"}
          ]
        }
      }

      assert {:error, "input_validation_failed: " <> json} =
               BlueprintValidation.run_input_validation(bundle)

      assert %{"version" => "validation.report/v1", "issues" => [%{"code" => unquote(code)}]} =
               Jason.decode!(json)

      refute json =~ "later"
    end
  end

  test "invalid service entries retain their positions and cannot be reported as passing" do
    assert {:ok, report} = ServicePreflight.check_services(["service", 42])
    assert report["ok"] == false

    assert Enum.map(report["issues"], &{&1["code"], &1["location"]["path"]}) == [
             {"service.requirement_type", "required_services.0"},
             {"service.requirement_type", "required_services.1"}
           ]

    assert Enum.all?(report["results"], &(&1["required"] and &1["status"] == "invalid"))
  end
end
