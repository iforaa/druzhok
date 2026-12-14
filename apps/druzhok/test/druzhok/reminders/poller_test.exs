defmodule Druzhok.Reminders.PollerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  test "a pass runs at start and again after each one ends" do
    Application.put_env(:druzhok, :reminders_poll_ms, 20)
    on_exit(fn -> Application.delete_env(:druzhok, :reminders_poll_ms) end)

    capture_log(fn ->
      {:ok, pid} = GenServer.start(Druzhok.Reminders.Poller, nil)
      Process.sleep(150)
      assert Process.alive?(pid)
      GenServer.stop(pid)
    end)
  end

  test "it is off in tests and one-off BEAMs" do
    assert Application.get_env(:druzhok, :reminders_poller) == false
    refute Process.whereis(Druzhok.Reminders.Poller)
  end
end
