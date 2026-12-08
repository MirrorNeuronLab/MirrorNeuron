defmodule MirrorNeuron.Runtime.WorkflowLedger.RunIdTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runtime.WorkflowLedger.State

  test "new run IDs are accepted as runtime directory identifiers" do
    # A leading "_" or "-" is rejected by the native runtime services.
    for _ <- 1..1_000 do
      assert State.existing_run_id(nil) =~ ~r/\A[a-z0-9]{20}\z/
    end
  end
end
