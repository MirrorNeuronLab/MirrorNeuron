defmodule MirrorNeuron.RuntimeTest.AutoFixFetchRunner do
  @moduledoc false
  # Fails like an unreachable source unless the attempt carries an auto-fix hint.
  def run(payload, _config, _opts) do
    if is_map(payload) and is_map(payload["_mn_auto_fix"]) do
      body = %{"source" => "live", "hint" => payload["_mn_auto_fix"]["hint"]}

      {:ok,
       %{
         "sandbox_name" => "auto-fix-fetch",
         "exit_code" => 0,
         "stdout" =>
           Jason.encode!(%{
             "emit_messages" => [%{"type" => "fetch_done", "body" => body}],
             "complete_step" => body
           }),
         "stderr" => "",
         "logs" => ""
       }}
    else
      {:error,
       %{"exit_code" => 1, "error" => "connection refused by sources.invalid", "logs" => ""}}
    end
  end
end

defmodule MirrorNeuron.RuntimeTest.AutoFixAdvisorRunner do
  @moduledoc false
  # Emits the decision configured on its node, like the SDK advisor handler.
  def run(_payload, config, _opts) do
    decision = Map.fetch!(config, "test_decision")

    {:ok,
     %{
       "sandbox_name" => "auto-fix-advisor",
       "exit_code" => 0,
       "stdout" =>
         Jason.encode!(%{
           "events" => [%{"type" => "workflow_auto_fix_decision", "payload" => decision}],
           "complete_step" => %{"auto_fix" => decision}
         }),
       "stderr" => "",
       "logs" => ""
     }}
  end
end

defmodule MirrorNeuron.RuntimeTest.AutoFixEchoRunner do
  @moduledoc false
  def run(payload, config, _opts) do
    body = %{"worker" => config["test_step"], "input" => payload}

    {:ok,
     %{
       "sandbox_name" => "auto-fix-echo",
       "exit_code" => 0,
       "stdout" =>
         Jason.encode!(%{
           "emit_messages" => [%{"type" => config["test_emit"], "body" => body}],
           "complete_step" => body
         }),
       "stderr" => "",
       "logs" => ""
     }}
  end
end
