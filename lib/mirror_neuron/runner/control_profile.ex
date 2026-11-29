defmodule MirrorNeuron.Runner.ControlProfile do
  @moduledoc "Execution semantics shared by SDK workers, independent of their process adapter."

  alias MirrorNeuron.Runtime.RecoverySafety

  def sdk(config) do
    case get_in(config, ["environment", "MN_WORKFLOW_STEP_HANDLER"]) do
      "mn_sdk.integrations.block_auxiliary" ->
        service()

      "mn_sdk.integrations.block_worker" ->
        # Only an explicitly checkpointed block may reconcile an interrupted invocation.
        resume =
          config["resume_from_checkpoint"] == true and config["idempotent"] == true and
            RecoverySafety.config_retry_safe?(config)

        %{restart_after_stop: resume, readiness: :invocation}

      _ ->
        %{restart_after_stop: false, readiness: :invocation}
    end
  end

  def service, do: %{restart_after_stop: true, readiness: :reported}
end
