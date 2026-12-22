defmodule MirrorNeuron.Persistence.RedisStore.RecordVersions do
  @moduledoc """
  One short token per saved run and job definition, replaced by every write.

  A reader that kept what it needs from a record compares the token instead of
  reading the record again. Tokens are random, so a deleted and recreated record
  never repeats one.
  """

  alias MirrorNeuron.Persistence.RedisStore.Keys

  def key(:job), do: Keys.key("jobs", "versions")
  def key(:job_definition), do: Keys.key("job-definitions", "versions")

  def new, do: 12 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
