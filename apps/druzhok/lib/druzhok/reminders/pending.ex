defmodule Druzhok.Reminders.Pending do
  @moduledoc """
  Adds of plain reminders under way, per bot (`Druzhok.Reminders`): a list
  waits for every add that started before it. A public ETS bag owned by this
  process; callers are not linked to it, so its restart never takes an add
  down with it (the add notices its entry is gone and refuses). An entry of
  a process that died without removing it is ignored and dropped.
  """

  use GenServer

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:bag, :public, :named_table, read_concurrency: true])
    {:ok, nil}
  end

  @doc "Mark this process's add as pending; the sequence number orders it."
  def register(instance_id, seq), do: :ets.insert(@table, {instance_id, seq, self()})

  @doc "Unmark it."
  def unregister(instance_id, seq), do: :ets.delete_object(@table, {instance_id, seq, self()})

  @doc "Whether this process's add is still marked (false after a restart)."
  def registered?(instance_id, seq),
    do: :ets.match_object(@table, {instance_id, seq, self()}) != []

  @doc "Sequence numbers of the bot's adds whose process is alive."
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
end
