defmodule Druzhok.Speech.Jobs do
  @moduledoc """
  What a voice answer has already bought, so a retry never pays twice
  (spec `docs/superpowers/specs/2026-11-30-voice-music-design.md`, «Retries must never pay twice»). hermes's OpenAI client
  retries a timeout, 408, 409, 429 and 5xx with the same `x-idempotency-key`;
  each request's pieces are kept here under `{instance_id, key}` for 15 min,
  each with its gateway job id once submitted and its bytes once downloaded,
  so a repeat resumes every piece and submits only the ones never submitted.

  `run/3` holds one lock per key: a retry that arrives while the first
  attempt still works (its client gave up, the handler did not) waits for it
  and then finds its pieces done.
  """

  use GenServer

  @table __MODULE__
  @ttl_ms 15 * 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs `fun.(pieces_or_nil)` under the lock of `{instance_id, key}`, with what
  an earlier attempt stored (nil when none). `fun` saves progress with `put/2`.
  """
  def run(instance_id, key, fun) do
    id = {instance_id, key}

    :global.trans({{__MODULE__, id}, self()}, fn -> fun.(get(id)) end, [node()], :infinity)
  end

  @doc "The stored pieces of `id`, or nil."
  def get(id) do
    now = now()

    case :ets.lookup(@table, id) do
      [{^id, expires, pieces}] when expires > now -> pieces
      _ -> nil
    end
  end

  @doc "Stores `pieces` for `id` for the next 15 min."
  def put(id, pieces) do
    now = now()
    :ets.insert(@table, {id, now + @ttl_ms, pieces})
    :ets.select_delete(@table, [{{:_, :"$1", :_}, [{:<, :"$1", now}], [true]}])
    :ok
  end

  @doc false
  def reset, do: :ets.delete_all_objects(@table)

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end
end
