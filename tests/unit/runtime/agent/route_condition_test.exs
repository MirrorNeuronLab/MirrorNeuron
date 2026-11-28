defmodule MirrorNeuron.Runtime.RouteConditionTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Message
  alias MirrorNeuron.Runtime.RouteCondition

  test "evaluates structured and expression conditions without arbitrary code" do
    message =
      Message.new(
        "job-1",
        "router",
        "sink",
        "classified_request",
        %{"domain" => "finance", "confidence" => 0.92},
        headers: %{"tenant" => "regulated"}
      )

    context = RouteCondition.context(message, %{"priority" => "high"}, %{count: 2})

    assert RouteCondition.matches?(%{"expr" => "${payload.priority} == \"high\""}, context)
    assert RouteCondition.matches?(%{"expr" => "${message.body.confidence} >= 0.9"}, context)

    assert RouteCondition.matches?(
             %{"path" => "message.headers.tenant", "op" => "==", "value" => "regulated"},
             context
           )

    assert RouteCondition.matches?(%{"path" => "state.count", "op" => ">", "value" => 1}, context)
    refute RouteCondition.matches?(%{"expr" => "${message.body.domain} == \"support\""}, context)
  end

  test "validates supported condition shapes" do
    assert :ok = RouteCondition.validate(%{"expr" => "${state.confidence} >= 0.7"})

    assert :ok =
             RouteCondition.validate(%{
               "all" => [%{"path" => "payload.domain", "value" => "finance"}]
             })

    assert {:error, reason} = RouteCondition.validate(%{"expr" => "System.halt()"})
    assert reason =~ "unsupported route condition expression"
  end

  test "composes existence, membership, containment, and numeric comparisons" do
    context = %{
      "payload" => %{
        list: ["high", "2.5"],
        text: "ready now",
        record: %{"current" => true},
        enabled: false
      }
    }

    checks = [
      %{"expr" => "${payload.enabled} exists"},
      %{"expr" => "${payload.list.1} <= 2.5"},
      %{"expr" => "${payload.list.1} < 3"},
      %{"expr" => "${payload.list.0} != 'low'"},
      %{"expr" => "${payload.list.0} in [\"high\", \"medium\"]"},
      %{"expr" => "${payload.list} contains 'high'"},
      %{"expr" => "${payload.text} contains 'ready'"},
      %{"expr" => "${payload.record} contains 'current'"},
      %{"not" => %{"expr" => "${payload.unknown.deep} exists"}},
      %{"not" => %{"expr" => "${payload.list.0} > 1"}},
      %{"not" => %{"expr" => "${payload.enabled} < 1"}},
      %{
        "any" => [
          %{"expr" => "${payload.list.unknown} exists"},
          %{"expr" => "${payload.enabled} == false"}
        ]
      }
    ]

    for check <- checks do
      assert :ok = RouteCondition.validate(check)
      assert RouteCondition.matches?(check, context), inspect(check)
    end

    assert RouteCondition.matches?(%{"all" => checks}, context)
    refute RouteCondition.matches?(%{"expr" => "${payload.enabled.value} exists"}, context)
    refute RouteCondition.matches?(%{"expr" => "${payload.enabled} contains 'false'"}, context)
    refute RouteCondition.matches?(%{"expr" => "${payload.enabled} in false"}, context)
  end

  test "a malformed member cannot make a compound route valid" do
    assert {:error, message} = RouteCondition.validate(%{"any" => [123]})
    assert message == "compound route conditions must contain maps"

    assert {:error, message} =
             RouteCondition.validate(%{"all" => [%{"path" => "payload.count", "op" => ">"}]})

    assert message =~ "missing value"
    refute RouteCondition.matches?(%{"expr" => "${payload.count} nonsense 3"}, %{})
  end
end
