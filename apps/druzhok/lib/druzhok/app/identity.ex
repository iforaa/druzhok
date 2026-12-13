defmodule Druzhok.App.Identity do
  @moduledoc "Short-lived app state. Gateway keys are indexed by digest and never cached in plaintext."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def init(_) do
    :ets.new(__MODULE__, [:named_table, :public, :set])
    schedule()
    {:ok, nil}
  end

  defp schedule, do: Process.send_after(self(), :sweep, 60_000)

  def handle_info(:sweep, state) do
    :ets.select_delete(__MODULE__, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now()}], [true]}])
    schedule()
    {:noreply, state}
  end

  defp now, do: System.monotonic_time(:second)
  def touch(id), do: put({:activity, id}, now(), 86_400)

  def recent?(id, cutoff) do
    case get({:activity, id}) do
      nil -> false
      at -> now() - at < DateTime.diff(DateTime.utc_now(), cutoff)
    end
  end

  def hash(value), do: :crypto.hash(:sha256, value)

  def lookup(key) do
    digest = hash(key)

    case get(digest) do
      nil ->
        with {:ok, account} <- Druzhok.Ruoc.app_identity(key) do
          lock(account, fn ->
            if deleted?(account) do
              {:error, :invalid_key}
            else
              put(digest, account, 60)
              {:ok, account}
            end
          end)
        end

      account ->
        {:ok, account}
    end
  end

  def lock(account, fun), do: :global.trans({{__MODULE__, account}, self()}, fun)

  def drop(account) do
    # Fence a response in flight while the gateway finishes deleting its keys.
    put({:deleted, account}, true, 3600)
    :ets.match_delete(__MODULE__, {:_, account, :_})
  end

  def deleted?(account) do
    import Ecto.Query

    get({:deleted, account}) != nil or
      Druzhok.Repo.exists?(
        from(d in "gateway_deletions", where: d.account_hash == ^hash(account))
      )
  end

  def get(key) do
    case :ets.lookup(__MODULE__, key) do
      [{_, v, until}] -> if until > now(), do: v
      [] -> nil
    end
  end

  def put(key, value, ttl), do: :ets.insert(__MODULE__, {key, value, now() + ttl})
end
