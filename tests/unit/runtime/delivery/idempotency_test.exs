defmodule MirrorNeuron.Runtime.IdempotencyTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.Runtime.Idempotency

  @table :mirror_neuron_idempotency_v1

  setup do
    :ets.delete_all_objects(@table)
    on_exit(fn -> :ets.delete_all_objects(@table) end)
  end

  test "overlapping retries execute the effect once and replay the same receipt" do
    parent = self()

    first =
      Task.async(fn ->
        Idempotency.run("create-job", "same", %{n: 1}, fn ->
          send(parent, :started)

          receive do
            :finish -> {:ok, "original"}
          after
            5_000 -> flunk("operation was never released")
          end
        end)
      end)

    assert_receive :started, 1_000
    assert :independent = Idempotency.run("create-job", "other", %{}, fn -> :independent end)

    assert {:error, :idempotency_key_reused} =
             Idempotency.run("create-job", "same", %{n: 2}, fn -> flunk("wrong payload") end)

    retry =
      Task.async(fn ->
        Idempotency.run("create-job", "same", %{n: 1}, fn ->
          send(parent, :duplicate_effect)
          {:ok, "duplicate"}
        end)
      end)

    # Allow a serialized retry to block on the original without deadlocking it.
    early = Task.yield(retry, 250)
    send(first.pid, :finish)
    assert Task.await(first) == {:ok, "original"}
    result = early || Task.yield(retry, 1_000)
    refute_received :duplicate_effect
    assert result == {:ok, {:ok, "original"}}
  end

  test "a crash after the effect but before its receipt cannot double-charge a retry" do
    # The counter is owned by the test, so the effect survives the caller.
    charges = :atomics.new(1, [])
    parent = self()
    debit = fn -> :atomics.add_get(charges, 1, 1) end

    {pid, ref} =
      spawn_monitor(fn ->
        Idempotency.run("billing", "debit", %{amount: 1}, fn ->
          send(parent, {:charged, debit.()})
          exit(:after_debit)
        end)
      end)

    assert_receive {:charged, 1}, 1_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :after_debit}, 1_000

    assert {:error, :idempotency_outcome_unknown} =
             Idempotency.run("billing", "debit", %{amount: 1}, debit)

    assert :atomics.get(charges, 1) == 1
  end

  test "a killed owner leaves an unknown outcome for waiting and future callers" do
    parent = self()

    owner =
      spawn(fn ->
        Idempotency.run("billing", "killed", %{}, fn ->
          send(parent, :debited)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :debited, 1_000

    retry = fn ->
      Idempotency.run("billing", "killed", %{}, fn -> flunk("repeated debit") end)
    end

    waiting = Task.async(retry)
    Process.exit(owner, :kill)
    assert {:error, :idempotency_outcome_unknown} = Task.await(waiting)
    assert {:error, :idempotency_outcome_unknown} = retry.()
  end

  test "caught exits do not leave a live caller holding a reservation" do
    assert catch_exit(Idempotency.run("job", "exit", %{}, fn -> exit(:lost) end)) == :lost

    assert {:error, :idempotency_outcome_unknown} =
             Idempotency.run("job", "exit", %{}, fn -> flunk("repeated effect") end)
  end

  test "recursive execution of the same key cannot deadlock its owner" do
    assert :done =
             Idempotency.run("job", "nested", %{}, fn ->
               assert {:error, :idempotency_in_progress} =
                        Idempotency.run("job", "nested", %{}, fn -> flunk("recursive effect") end)

               :done
             end)
  end

  test "a conflict cannot poison a receipt or reserve the key in another scope" do
    assert :a = Idempotency.run("job-a", "key", %{n: 1}, fn -> :a end)

    assert {:error, :idempotency_key_reused} =
             Idempotency.run("job-a", "key", %{n: 2}, fn -> flunk("conflicting effect") end)

    assert :b = Idempotency.run("job-b", "key", %{n: 2}, fn -> :b end)
    assert :a = Idempotency.run("job-a", "key", %{n: 1}, fn -> flunk("lost receipt") end)
  end

  test "an exception before completion allows a later successful retry" do
    assert_raise RuntimeError, fn ->
      Idempotency.run("submit", "retry", %{}, fn -> raise "interrupted" end)
    end

    assert :ok = Idempotency.run("submit", "retry", %{}, fn -> :ok end)
    assert :ok = Idempotency.run("submit", "retry", %{}, fn -> flunk("repeated") end)
  end

  test "keyed results survive the request process that created them" do
    parent = self()

    first =
      Task.async(fn ->
        Idempotency.run("schedule:job-1", "request-1", %{delay_ms: 60_000}, fn ->
          send(parent, :operation_ran)
          {:ok, %{schedule_id: "schedule-1"}}
        end)
      end)
      |> Task.await()

    assert first == {:ok, %{schedule_id: "schedule-1"}}
    assert_receive :operation_ran
    assert :ets.info(@table, :owner) == Process.whereis(Idempotency)

    replayed =
      Task.async(fn ->
        Idempotency.run("schedule:job-1", "request-1", %{delay_ms: 60_000}, fn ->
          send(parent, :operation_ran_again)
          {:ok, %{schedule_id: "schedule-2"}}
        end)
      end)
      |> Task.await()

    assert replayed == first
    refute_receive :operation_ran_again
  end

  test "reusing a key with a different payload remains a conflict" do
    assert {:ok, :created} =
             Idempotency.run("create-job", "request-2", %{job_id: "job-1"}, fn ->
               {:ok, :created}
             end)

    assert {:error, :idempotency_key_reused} =
             Idempotency.run("create-job", "request-2", %{job_id: "job-2"}, fn ->
               {:ok, :duplicate}
             end)
  end
end
