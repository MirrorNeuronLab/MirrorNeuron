defmodule MirrorNeuron.Persistence.CancellationFenceTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.Persistence.{CancellationStore, RedisStore}

  @job "execution"

  test "missing job and cancellation records never create an acknowledgement or a clear" do
    assert {:error, "job execution was not found"} = CancellationStore.request(@job, ["worker"])

    for operation <- [
          fn -> CancellationStore.mark_public_cleared(@job) end,
          fn -> CancellationStore.finalize_public_clear(@job) end,
          fn -> CancellationStore.acknowledge(@job, "worker") end
        ] do
      assert {:error, "cancellation for job execution was not found"} = operation.()
    end

    refute CancellationStore.clearable?(@job)
    assert {:ok, []} = CancellationStore.list_pending_for_node("worker")
  end

  test "terminal runs cannot be reopened by late cancellation requests" do
    for status <- ~w(completed failed cancelled) do
      assert {:ok, _} = RedisStore.persist_job(status, %{"status" => status, "job_id" => status})
      assert {:ok, :terminal, nil} = CancellationStore.request(status, ["worker"])
      assert {:ok, %{"status" => ^status}} = RedisStore.fetch_job(status)
      refute CancellationStore.clearable?(status)
    end
  end

  describe "pending cancellation" do
    setup do
      assert {:ok, _} =
               RedisStore.persist_job(@job, %{
                 "job_id" => @job,
                 "status" => "running",
                 "lease_epoch" => 7
               })

      assert {:ok, :created, receipt} =
               CancellationStore.request(@job, ["alpha", "beta", "alpha", ""], "first")

      %{receipt: receipt}
    end

    test "retries preserve the original participants and request identity",
         %{receipt: original} do
      assert CancellationStore.clearable?(@job)
      assert {:ok, :existing, ^original} = CancellationStore.request(@job, ["different"], "retry")
    end

    test "an unrelated node gets the original receipt without changing the acknowledgement list",
         %{receipt: original} do
      assert {:ok, :not_target, ^original} = CancellationStore.acknowledge(@job, "different")
    end

    test "the final participant completes the same fenced cancellation" do
      assert {:ok, :pending, partial} = CancellationStore.acknowledge(@job, "beta")
      assert CancellationStore.pending_nodes(partial) == ["alpha"]
      assert {:ok, []} = CancellationStore.list_pending_for_node("beta")
      assert {:ok, [^partial]} = CancellationStore.list_pending_for_node("alpha")
      assert {:ok, :completed, final} = CancellationStore.acknowledge(@job, "alpha")
      assert final["request_id"] == "first"
      assert final["status"] == "acknowledged"
      assert CancellationStore.pending_nodes(final) == []

      assert {:ok, %{"status" => "cancelled", "cancellation_fence_epoch" => epoch}} =
               RedisStore.fetch_job(@job)

      assert epoch > 7
    end

    for {fault, expected} <- [
          {:missing_job, "job execution was not found"},
          {:missing_guard, {:cancellation_fence_missing, @job}},
          {:running, {:job_is_not_terminal, @job}},
          {:invalid, {:cancellation_not_clearable, "unknown"}}
        ] do
      test "public clearing refuses #{fault} and leaves durable intent in place", %{
        namespace: namespace
      } do
        key = namespace <> ":job:" <> @job

        command =
          case unquote(fault) do
            :missing_job -> ["DEL", key]
            :missing_guard -> ["DEL", key <> ":guard"]
            :running -> ["SET", key, Jason.encode!(%{"status" => "running"})]
            :invalid -> ["SET", key <> ":cancellation", Jason.encode!(%{"status" => "unknown"})]
          end

        assert {:ok, _} = Redix.command(MirrorNeuron.Redis.Connection, command)

        assert {:error, unquote(Macro.escape(expected))} =
                 CancellationStore.mark_public_cleared(@job)

        assert {:ok, pending} = CancellationStore.fetch(@job)
        refute pending["public_cleared_at"]
      end
    end
  end
end
