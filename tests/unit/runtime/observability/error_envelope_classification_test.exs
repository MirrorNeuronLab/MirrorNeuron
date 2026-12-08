defmodule MirrorNeuron.Runtime.ErrorEnvelopeClassificationTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runtime.ErrorEnvelope

  test "classifies failures from their message" do
    for {reason, code, category, retryable} <- [
          {"progress deadline passed", "workflow.step.progress_timeout", "timeout", false},
          {"missed heartbeat", "workflow.step.heartbeat_timeout", "timeout", false},
          {"request timed out", "workflow.step.timeout", "timeout", false},
          {"retry budget spent", "workflow.step.retry_exhausted", "runtime", false},
          {"lease lost", "scheduler.lease_unavailable", "scheduler", true},
          {"invalid input", "runtime.failure", "validation", false},
          {"cancelled by user", "runtime.failure", "cancelled", false}
        ] do
      error = ErrorEnvelope.normalize(reason)

      assert error["code"] == code, "code for #{reason}"
      assert error["details"]["category"] == category, "category for #{reason}"
      assert error["details"]["retryable"] == retryable, "retryable for #{reason}"
      assert error["remediation"] != ""
    end
  end

  test "uses the component to describe an otherwise unclassified failure" do
    runner = ErrorEnvelope.normalize("boom", component: "job_runner")
    assert runner["code"] == "runtime.job_runner.failed"
    assert runner["desc"] == "Job runner failed"
    assert runner["remediation"] =~ "job lease state"

    coordinator = ErrorEnvelope.normalize("boom", component: "job_coordinator")
    assert coordinator["code"] == "runtime.job.failed"
    assert coordinator["desc"] == "Runtime job failed"
  end

  test "records the shape of non-string reasons" do
    assert ErrorEnvelope.normalize(:boom)["details"]["reason_type"] == "atom"
    assert ErrorEnvelope.normalize({:error, 1})["details"]["reason_type"] == "tuple"
    assert ErrorEnvelope.normalize([1, 2])["details"]["reason_type"] == "list"
    assert ErrorEnvelope.normalize(42)["details"]["reason_type"] == "term"
    assert ErrorEnvelope.normalize("")["desc"] == "Runtime failure"
  end

  test "takes the message from reason or desc fields" do
    for reason <- [
          %{message: "from message"},
          %{"reason" => "from reason"},
          %{reason: "from reason"},
          %{"desc" => "from desc"},
          %{desc: "from desc"}
        ] do
      assert ErrorEnvelope.normalize(reason)["details"]["message"] =~ "from "
    end
  end

  test "honours an explicit retryable override" do
    assert ErrorEnvelope.normalize("boom", retryable: "yes")["details"]["retryable"]
    refute ErrorEnvelope.normalize("lease lost", retryable: false)["details"]["retryable"]
  end

  test "reads descriptions and recognises envelopes with atom keys" do
    version = ErrorEnvelope.schema_version()

    assert ErrorEnvelope.desc(%{desc: "ready made"}) == "ready made"
    assert ErrorEnvelope.desc(:boom) == "Boom"
    assert ErrorEnvelope.error?(%{schema_version: version})
    refute ErrorEnvelope.error?("boom")

    error = ErrorEnvelope.normalize(%{schema_version: version, code: "custom.code"})
    assert error["code"] == "custom.code"
    assert error["severity"] == "ERROR"
    assert is_binary(error["details"]["message"])
  end

  test "compacts an existing envelope that exceeds the size limit" do
    oversized = %{
      "schema_version" => ErrorEnvelope.schema_version(),
      "desc" => "too big",
      "details" => %{"blob" => String.duplicate("x", 20_000)}
    }

    error = ErrorEnvelope.normalize(oversized)

    assert error["details"] == %{"message" => "too big", "truncated" => true}
    assert Enum.map(error["links"], & &1["rel"]) == ["errors", "events", "logs"]
  end

  test "keeps only the tail of long command output" do
    logs = String.duplicate("early\n", 1_000) <> "final line"
    error = ErrorEnvelope.normalize(%{"exit_code" => 2, "stderr" => logs})

    assert error["code"] == "runtime.command.failed"
    assert error["desc"] == "Command exited with code 2: final line"
    assert String.starts_with?(error["details"]["logs"], "[earlier output omitted]")
    assert String.ends_with?(error["details"]["logs"], "final line")
  end
end
