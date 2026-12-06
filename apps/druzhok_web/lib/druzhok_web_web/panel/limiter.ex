defmodule DruzhokWebWeb.Panel.Limiter do
  @moduledoc """
  Requests per client IP per minute for the bot panel's API: an ETS counter
  per `{ip, minute}`, swept every minute. Also one action per key per few
  seconds (`take/2`, «Новый разговор»): `{{:once, key}, :once, {until, ref}}`
  rows, checked and written inside the process so two taps cannot both pass.
  """

  use GenServer

  @table :druzhok_panel_limiter

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Counts one request from `ip`; false when it is over `per_minute`."
  def allow?(ip, per_minute) do
    minute = div(System.system_time(:second), 60)
    :ets.update_counter(@table, {ip, minute}, 1, {{ip, minute}, 0}) <= per_minute
  rescue
    # No table (the process is not running): never lock the owner out.
    ArgumentError -> true
  end

  @doc """
  Takes `key` for `seconds` unless someone holds it: `{:ok, ref}` or `:busy`.
  `hold/3` and `forget/2` act only while `ref` still owns it, so a late
  finish never shortens or frees a later taker's slot. `{:ok, nil}` when the
  process is not running (never lock the owner out).
  """
  def take(key, seconds) do
    GenServer.call(__MODULE__, {:take, key, seconds})
  catch
    :exit, _ -> {:ok, nil}
  end

  @doc "Holds `key` for `seconds` from now (the action happened)."
  def hold(key, ref, seconds), do: owned(key, ref, {:hold, seconds})

  @doc "Lets `key` through again at once (the action did not happen)."
  def forget(key, ref), do: owned(key, ref, :forget)

  defp owned(_key, nil, _what), do: :ok

  defp owned(key, ref, what) do
    GenServer.call(__MODULE__, {:owned, key, ref, what})
  catch
    :exit, _ -> :ok
  end

  @doc false
  def reset(key) do
    :ets.delete(@table, {:once, key})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def handle_call({:take, key, seconds}, _from, state) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, {:once, key}) do
      [{_, :once, {until, _}}] when until > now ->
        {:reply, :busy, state}

      _ ->
        ref = make_ref()
        :ets.insert(@table, {{:once, key}, :once, {now + seconds * 1000, ref}})
        {:reply, {:ok, ref}, state}
    end
  end

  def handle_call({:owned, key, ref, what}, _from, state) do
    case :ets.lookup(@table, {:once, key}) do
      [{_, :once, {_, ^ref}}] ->
        case what do
          :forget ->
            :ets.delete(@table, {:once, key})

          {:hold, seconds} ->
            until = System.monotonic_time(:millisecond) + seconds * 1000
            :ets.insert(@table, {{:once, key}, :once, {until, ref}})
        end

      _ ->
        :ok
    end

    {:reply, :ok, state}
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    minute = div(System.system_time(:second), 60)
    :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", minute}], [true]}])
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(@table, [{{:_, :once, {:"$1", :_}}, [{:<, :"$1", now}], [true]}])
    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :sweep, 60_000)
end
