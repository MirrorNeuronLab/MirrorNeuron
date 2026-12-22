defmodule MirrorNeuron.Persistence.FencedJobStore do
  @moduledoc false

  # Keep the fence, job projection and optional terminal event in one Redis
  # transaction. A lost command response may safely replay this exact identity.
  # Once a run is finalized its status is absorbing (-4): a writer that read the
  # record before finalization, such as an orphan sweep restart, cannot reopen
  # it. Only a checkpoint retry, which names the finalization it reopens, may
  # change the status. Metadata writes that keep the status are unaffected.
  # The unfinished run index follows the root record, so a write of the summary
  # alone leaves it as it is.
  @script ~S"""
  local guard = ARGV[3]
  local prior = redis.call('GET', KEYS[3])
  if prior then
    prior = cjson.decode(prior)
    if ARGV[1] == '' and prior.delivery then
      local projection = cjson.decode(guard)
      if not projection.delivery then
        projection.delivery = prior.delivery
        guard = cjson.encode(projection)
      end
    end
    local incoming = tonumber(ARGV[5])
    local epoch = tonumber(prior.lease_epoch)
    if tonumber(prior.cancellation_fence_epoch) then return -2 end
    if epoch and (incoming < epoch) then return -1 end
    if ARGV[6] ~= '' and type(prior.finalization_id) == 'string' then
      if prior.finalization_id == ARGV[7] then return 0 end
      return -3
    end
    if ARGV[6] == '' and type(prior.finalization_id) == 'string' then
      local next_guard = cjson.decode(guard)
      if next_guard.status ~= prior.status and
         next_guard.reopen_finalization_id ~= prior.finalization_id then
        return -4
      end
    end
  end
  if ARGV[1] ~= '' then
    redis.call('SET', KEYS[1], ARGV[1])
    if ARGV[11] == '' then
      redis.call('HDEL', KEYS[7], ARGV[4])
    else
      redis.call('HSET', KEYS[7], ARGV[4], ARGV[11])
    end
  end
  redis.call('HSET', KEYS[8], ARGV[4], ARGV[12])
  redis.call('SET', KEYS[2], ARGV[2])
  redis.call('SET', KEYS[3], guard)
  local added = redis.call('SADD', KEYS[4], ARGV[4])
  if ARGV[6] ~= '' then
    redis.call('SETNX', KEYS[6], redis.call('LLEN', KEYS[5]))
    redis.call('INCR', KEYS[6])
    redis.call('RPUSH', KEYS[5], ARGV[6])
    local maximum = tonumber(ARGV[8])
    if maximum > 0 then redis.call('LTRIM', KEYS[5], -maximum, -1) end
    local ttl = tonumber(ARGV[9])
    if ttl > 0 then
      redis.call('EXPIRE', KEYS[5], ttl)
      redis.call('EXPIRE', KEYS[6], ttl)
    end
    redis.call('PUBLISH', ARGV[10], ARGV[6])
  end
  return added
  """

  def write(command, keys, args), do: command.(["EVAL", @script, "8" | keys ++ args])
end
