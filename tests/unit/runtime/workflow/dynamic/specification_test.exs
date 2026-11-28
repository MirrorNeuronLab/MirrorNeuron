defmodule MirrorNeuron.Runtime.DynamicWorkflowSpecTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runtime.DynamicWorkflowSpec

  test "accepts pre-admitted templates and non-overlapping mutable regions" do
    assert DynamicWorkflowSpec.validation_errors(flow(), ["planner", "runner"]) == []

    listed = put_in(flow(), ["dynamic", "templates"], [%{"id" => "part", "agent_id" => "runner"}])
    assert DynamicWorkflowSpec.validation_errors(listed, ["runner"]) == []

    fanout =
      update_in(flow(), ["dynamic", "regions"], fn [region] ->
        [%{region | "strategy" => "checkpoint_fanout", "mutable_edges" => []}]
      end)

    assert DynamicWorkflowSpec.validation_errors(fanout, ["runner"]) == []
  end

  test "rejects ambiguous templates, undeclared workers, and fixed-step shadowing" do
    templates = [
      %{"id" => "part", "run" => "unadmitted"},
      %{"id" => "part"},
      %{"id" => "plan", "run" => "runner"},
      %{"id" => "bad id", "agent_id" => "runner"}
    ]

    invalid = put_in(flow(), ["dynamic", "templates"], templates)
    errors = DynamicWorkflowSpec.validation_errors(invalid, ["runner"])

    assert Enum.sort(errors) ==
             Enum.sort([
               "dynamic template part worker unadmitted is not pre-admitted",
               "dynamic template part must declare run or agent_id",
               "dynamic template id plan collides with a fixed step",
               ~s(dynamic template id "bad id" is invalid),
               "duplicate dynamic template id part"
             ])
  end

  test "regions may only replace the declared path and cannot share ownership" do
    [region] = flow()["dynamic"]["regions"]

    invalid = [
      {%{region | "mutable_edges" => ["absent"]}, "references an unknown mutable edge"},
      {%{region | "exit" => "plan"}, "mutable edges must connect its controller to its exit"},
      {%{region | "templates" => ["missing"]}, "references an unknown template"},
      {%{region | "controller" => "absent"}, "controller absent is not a fixed step"},
      {%{region | "exit" => "absent"}, "exit absent is not a fixed step"},
      {%{region | "mutable_edges" => []}, "must declare mutable_edges"},
      {%{region | "strategy" => "checkpoint_fanout"}, "cannot declare mutable_edges"},
      {%{region | "templates" => []}, "must allow at least one template"},
      {%{region | "strategy" => "unknown"}, "has unsupported strategy"}
    ]

    for {changed, message} <- invalid do
      candidate = put_in(flow(), ["dynamic", "regions"], [changed])

      assert Enum.any?(
               DynamicWorkflowSpec.validation_errors(candidate, ["runner"]),
               &String.contains?(&1, message)
             )
    end

    duplicate = put_in(flow(), ["dynamic", "regions"], [region, region])

    assert ["duplicate dynamic region id expansion"] =
             DynamicWorkflowSpec.validation_errors(duplicate, ["runner"])

    shared = put_in(flow(), ["dynamic", "regions"], [region, %{region | "id" => "second"}])

    assert ["mutable workflow edge replace belongs to more than one dynamic region"] =
             DynamicWorkflowSpec.validation_errors(shared, ["runner"])
  end

  test "patch budgets have explicit positive bounds" do
    limits = %{
      "max_patches" => 100_001,
      "max_active_steps" => 0,
      "max_operations_per_patch" => 257,
      "max_instance_input_bytes" => "unbounded"
    }

    errors =
      flow()
      |> put_in(["dynamic", "limits"], limits)
      |> DynamicWorkflowSpec.validation_errors(["runner"])

    assert Enum.sort(errors) ==
             Enum.sort([
               "dynamic limit max_patches must be a positive integer no greater than 100000",
               "dynamic limit max_active_steps must be a positive integer no greater than 1000",
               "dynamic limit max_operations_per_patch must be a positive integer no greater than 256",
               "dynamic limit max_instance_input_bytes must be a positive integer"
             ])

    invalid = put_in(flow(), ["dynamic", "limits"], [])

    assert ["dynamic.limits must be an object"] =
             DynamicWorkflowSpec.validation_errors(invalid, ["runner"])
  end

  defp flow do
    %{
      "mode" => "dynamic_dag",
      "steps" => [%{"id" => "plan"}, %{"id" => "finish"}],
      "graph" => %{"edges" => [%{"id" => "replace", "from" => "plan", "to" => "finish"}]},
      "dynamic" => %{
        "enabled" => true,
        "apply_at" => "between_steps",
        "templates" => %{"part" => %{"run" => "runner"}},
        "regions" => [
          %{
            "id" => "expansion",
            "strategy" => "replace_path",
            "controller" => "plan",
            "exit" => "finish",
            "templates" => ["part"],
            "mutable_edges" => ["replace"]
          }
        ],
        "limits" => %{"max_patches" => 8, "max_instance_input_bytes" => 4096}
      }
    }
  end
end
