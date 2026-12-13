defmodule Druzhok.Lifecycle.StartGateTest do
  # async: false: app env and global locks.
  use ExUnit.Case, async: false

  alias Druzhok.Lifecycle.StartGate

  setup do
    prev = Application.get_env(:druzhok, :lifecycle)
    on_exit(fn -> Application.put_env(:druzhok, :lifecycle, prev) end)
    :ok
  end

  defp env(kw),
    do: Application.put_env(:druzhok, :lifecycle, Keyword.merge(Application.get_env(:druzhok, :lifecycle, []), kw))

  # Holds `id` from another process until told to let go.
  defp hold(id) do
    test = self()

    pid =
      spawn(fn ->
        :global.trans({id, self()}, fn ->
          send(test, :held)

          receive do
            :release -> :ok
          end
        end, [node()], 0)
      end)

    assert_receive :held
    pid
  end

  # A start held open in another process, through the gate.
  defp start_held do
    test = self()

    pid =
      spawn(fn ->
        StartGate.with_slot(fn ->
          send(test, {:in, self()})

          receive do
            :release -> :ok
          end
        end)
      end)

    receive do
      {:in, ^pid} -> {:ok, pid}
    after
      300 -> :refused
    end
  end

  describe "concurrency/0" do
    test "1 outside queue mode, whatever the setting" do
      env(bot_slots: nil, start_concurrency: 3)
      assert StartGate.concurrency() == 1
    end

    test "queue mode: the setting, clamped to 4; bad values are 1" do
      env(bot_slots: 8, start_concurrency: 2)
      assert StartGate.concurrency() == 2
      env(start_concurrency: 9)
      assert StartGate.concurrency() == 4
      env(start_concurrency: 0)
      assert StartGate.concurrency() == 1
    end

    test "is an operator setting" do
      assert "start_concurrency" in Druzhok.Settings.keys()
    end
  end

  describe "permits" do
    test "queue mode N=1: a second start is refused while one runs" do
      env(bot_slots: 8, start_concurrency: 1)
      {:ok, a} = start_held()
      assert start_held() == :refused
      send(a, :release)
    end

    test "queue mode N=2: two run, a third is refused" do
      env(bot_slots: 8, start_concurrency: 2)
      {:ok, a} = start_held()
      {:ok, b} = start_held()
      assert start_held() == :refused
      send(a, :release)
      send(b, :release)
    end

    test "outside queue mode a start is refused while any permit is held" do
      env(bot_slots: nil, start_meminfo: nil)
      holder = hold({StartGate, {:permit, 2}})
      assert StartGate.with_slot(fn -> :ran end) == {:busy, :lock}
      send(holder, :release)
      Process.sleep(20)
      assert StartGate.with_slot(fn -> :ran end) == :ran
    end
  end

  describe "admission" do
    test "a held admission lock is waited for, then passed" do
      env(bot_slots: 8, start_concurrency: 2)
      holder = hold({StartGate, :admit})
      Process.send_after(holder, :release, 100)
      assert StartGate.with_slot(fn -> {:ok, :v} end, fn v -> {:started, v} end) == {:started, :v}
    end

    test "held past the bounded wait: busy, and the permit is given back" do
      env(bot_slots: 8, start_concurrency: 1)
      holder = hold({StartGate, :admit})
      assert StartGate.with_slot(fn -> {:ok, :v} end, fn _ -> :started end) == {:busy, :lock}
      send(holder, :release)
      Process.sleep(20)
      # From another process: the same pid could take its own leaked permit again.
      test = self()
      spawn(fn -> send(test, StartGate.with_slot(fn -> {:ok, :v} end, fn _ -> :started end)) end)
      assert_receive :started, 1_000
    end

    test "count and write under one lock: two starters, one slot, only one gets in" do
      env(bot_slots: 8, start_concurrency: 2)
      {:ok, slots} = Agent.start_link(fn -> 1 end)
      test = self()

      # Reads the count, waits (the window a race needs), then takes the slot.
      admit = fn ->
        left = Agent.get(slots, & &1)
        Process.sleep(50)

        if left > 0 do
          Agent.update(slots, &(&1 - 1))
          {:ok, nil}
        else
          {:busy, :full}
        end
      end

      for _ <- 1..2,
          do: spawn(fn -> send(test, {:result, StartGate.with_slot(admit, fn nil -> :started end)}) end)

      results = for _ <- 1..2, do: receive(do: ({:result, r} -> r), after: (2_000 -> :timeout))
      assert Enum.sort(results) == Enum.sort([:started, {:busy, :full}])
      assert Agent.get(slots, & &1) == 0
    end

    test "what admit refuses with comes back, and start does not run" do
      env(bot_slots: 8)
      assert StartGate.with_slot(fn -> {:busy, :full} end, fn _ -> flunk("started") end) == {:busy, :full}
    end
  end
end
