defmodule Druzhok.Reminders.Poller do
  @moduledoc """
  Sends due plain reminders (`Druzhok.Reminders.send_due/1`) every 15 s, the
  first pass right after boot, so rows due while druzhok was down are picked up
  (late ones by the lateness rules there). A pass still running when the next
  is due is not started twice. Runs in druzhok.service only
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

  defp pass do
    Druzhok.Reminders.send_due()
  rescue
    e -> Logger.error("[reminders] poller pass crashed: #{inspect(e.__struct__)}")
  end
end
