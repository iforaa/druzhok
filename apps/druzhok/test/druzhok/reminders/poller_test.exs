defmodule Druzhok.Reminders.PollerTest do
  use ExUnit.Case, async: false

  # Each pass reports to the test and returns what the test queued (default 0).
  defp start(results, poll_ms) do
    me = self()
    {:ok, queue} = Agent.start(fn -> results end)

    Application.put_env(:druzhok, :reminders_poll_ms, poll_ms)

    Application.put_env(:druzhok, :reminders_pass, fn ->
      send(me, {:pass, System.monotonic_time(:millisecond)})

      Agent.get_and_update(queue, fn
        [r | rest] -> {r, rest}
        [] -> {0, []}
      end)
    end)

    {:ok, pid} = GenServer.start(Druzhok.Reminders.Poller, nil)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      Agent.stop(queue)
      Application.delete_env(:druzhok, :reminders_poll_ms)
      Application.delete_env(:druzhok, :reminders_pass)
    end)

    pid
  end

  test "a pass runs at start and again after each one ends" do
    start([], 50)
    assert_receive {:pass, t1}, 1_000
    assert_receive {:pass, t2}, 1_000
    assert_receive {:pass, _}, 1_000
    # The pause is between passes.
    assert t2 - t1 >= 50
  end

  test "a full pass is followed at once, until one comes back short" do
    start([:full, :full, 3], 10_000)
    assert_receive {:pass, _}, 1_000
    assert_receive {:pass, _}, 500
    assert_receive {:pass, _}, 500
    # The third was short: the next waits for the 10 s pause.
    refute_receive {:pass, _}, 300
  end

  test "one pass at a time: a pass left from a crashed poller makes the new one wait" do
    Application.put_env(:druzhok, :reminders_pass, fn -> 7 end)
    on_exit(fn -> Application.delete_env(:druzhok, :reminders_pass) end)
    me = self()

    holder =
      spawn(fn ->
        :global.trans(
          {{Druzhok.Reminders.Poller, :pass}, self()},
          fn ->
            send(me, :held)

            receive do
              :done -> :ok
            end
          end,
          [node()],
          0
        )
      end)

    assert_receive :held
    assert Druzhok.Reminders.Poller.pass() == :busy
    send(holder, :done)
    Process.sleep(50)
    assert Druzhok.Reminders.Poller.pass() == 7
  end

  test "a pass that keeps coming back busy or crashing never stops the poller" do
    start([:busy, :busy], 20)
    assert_receive {:pass, _}, 1_000
    assert_receive {:pass, _}, 1_000
    assert_receive {:pass, _}, 1_000
  end

  test "it is off in tests and one-off BEAMs" do
    assert Application.get_env(:druzhok, :reminders_poller) == false
    refute Process.whereis(Druzhok.Reminders.Poller)
  end
end
