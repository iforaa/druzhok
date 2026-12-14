defmodule Druzhok.Reminders.Poller do
  @moduledoc """
  Sends due plain reminders (`Druzhok.Reminders.send_due/1`) every 15 s, the
  first pass right after boot, so rows due while druzhok was down are picked up
  (late ones by the lateness rules there). The next pass is scheduled when one
  ends, and a node-wide lock keeps a pass left over from a crashed poller from
  overlapping a new one; a pass that took a whole batch (`:full`) is
  followed at once, until one comes back short. Runs in druzhok.service only
  (`Druzhok.Application`): a one-off BEAM must not send.
  """

  use GenServer
  require Logger

  @every_ms 15_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    send(self(), :tick)
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, nil) do
    task = Task.Supervisor.async_nolink(Druzhok.Reminders.TaskSup, &pass/0)
    {:noreply, task.ref}
  end

  # A pass that took a whole batch: more may be due, so the next one runs now.
  def handle_info({ref, :full}, ref) do
    Process.demonitor(ref, [:flush])
    send(self(), :tick)
    {:noreply, nil}
  end

  def handle_info({ref, _result}, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, next()}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, ref) do
    Logger.error("[reminders] poller pass died: #{class(reason)}")
    {:noreply, next()}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp next do
    Process.send_after(
      self(),
      :tick,
      Application.get_env(:druzhok, :reminders_poll_ms, @every_ms)
    )

    nil
  end

  # The shape only: an exception's message may quote a reminder's text.
  defp class({%{__struct__: mod}, _stack}), do: inspect(mod)
  defp class(reason) when is_atom(reason), do: inspect(reason)
  defp class(_), do: "crash"

  # `config :druzhok, :reminders_pass` stands in for send_due/0 in tests.
  # One pass at a time on this node: a pass outlives a poller that crashed
  # (the task is not linked), so a restarted poller's pass waits its turn and
  # comes back `:busy` (the poller pauses as usual).
  @doc false
  def pass do
    fun = Application.get_env(:druzhok, :reminders_pass, &Druzhok.Reminders.send_due/0)

    case :global.trans({{__MODULE__, :pass}, self()}, fun, [node()], 0) do
      :aborted -> :busy
      result -> result
    end
  rescue
    e -> Logger.error("[reminders] poller pass crashed: #{inspect(e.__struct__)}")
  end
end
