defmodule Druzhok.Reminders.Pending do
  @moduledoc """
  Adds of plain reminders under way, per bot (`Druzhok.Reminders`): a list
  waits for every add numbered before it. Numbers come from this process, and
  an add is numbered and entered in one call, so once a list has its number
  every add numbered below it is already in the table. A list also records,
  per bot, the highest number it has covered (`cover/2`): an add numbered
  below that must not store.

  Public ETS tables owned by this process; callers are not linked to it, so
  its restart never takes an add down with it (the add notices its entry is
  gone and refuses). An entry of a process that died without removing it is
  ignored and dropped.
  """

  use GenServer

  @table __MODULE__
  @covered Module.concat(__MODULE__, Covered)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:bag, :public, :named_table, read_concurrency: true])
    :ets.new(@covered, [:set, :public, :named_table])
    {:ok, nil}
  end

  @impl true
  def handle_call({:register, instance_id, pid}, _from, state) do
    seq = :erlang.unique_integer([:monotonic])
    :ets.insert(@table, {instance_id, seq, pid})
    {:reply, seq, state}
  end

  def handle_call(:next_seq, _from, state),
    do: {:reply, :erlang.unique_integer([:monotonic]), state}

  @doc "Number this process's add and enter it as pending, in one step. The number."
  def register(instance_id), do: GenServer.call(__MODULE__, {:register, instance_id, self()})

  @doc false
  # Tests: an add numbered `seq` earlier but entered only now.
  def register_at(instance_id, seq) do
    :ets.insert(@table, {instance_id, seq, self()})
    seq
  end

  @doc "A list's number: every add numbered below it is already entered."
  def next_seq, do: GenServer.call(__MODULE__, :next_seq)

  @doc "Remove this process's entry."
  def unregister(instance_id, seq), do: :ets.delete_object(@table, {instance_id, seq, self()})

  @doc "Whether this process's add is still entered (false after a restart)."
  def registered?(instance_id, seq),
    do: :ets.match_object(@table, {instance_id, seq, self()}) != []

  @doc "Numbers of the bot's adds whose process is alive."
  def seqs(instance_id) do
    for {_, seq, pid} = entry <- :ets.lookup(@table, instance_id), reduce: [] do
      acc ->
        if Process.alive?(pid) do
          [seq | acc]
        else
          :ets.delete_object(@table, entry)
          acc
        end
    end
  end

  @doc "A list numbered `seq` ran for the bot (call under the bot's lock)."
  def cover(instance_id, seq) do
    if seq > covered(instance_id), do: :ets.insert(@covered, {instance_id, seq})
    :ok
  end

  @doc "The highest list number that ran for the bot, or the lowest integer."
  def covered(instance_id) do
    case :ets.lookup(@covered, instance_id) do
      [{_, seq}] -> seq
      [] -> -(2 ** 62)
    end
  end
end
