defmodule Druzhok.StorageReservationsTest do
  # async: false — the Host stub and settings rows.
  use ExUnit.Case, async: false

  import Druzhok.BotFixtures
  import Ecto.Query, only: [from: 2]
  alias Druzhok.{HostStub, Instance, Repo, Settings, StorageReservations}

  @keys ~w(bot_disk_mb bot_disk_files bot_disk_reserve_mb)
  @mb 1024
  @gb 1024 * 1024
  @enf_kb @gb + 256 * 1024
  @used900 900 * 1024
  @used1000 1000 * 1024

  setup do
    clear = fn -> Repo.delete_all(from(s in Settings, where: s.key in ^@keys)) end
    clear.()
    on_exit(clear)
    HostStub.use()

    {:ok, clock} = Agent.start_link(fn -> 0 end)
    server = :"reservations_#{System.unique_integer([:positive])}"

    start_supervised!(
      {StorageReservations, name: server, clock: fn -> Agent.get(clock, & &1) end}
    )

    inst = relay_instance(%{})
    %{inst: inst, server: server, clock: clock}
  end

  defp used(inst, kb),
    do:
      HostStub.set_disk(
        inst.name,
        {:ok, %{used_kb: kb, limit_kb: @enf_kb, files: 1, file_limit: 125_000}}
      )

  defp later(clock, ms), do: Agent.update(clock, &(&1 + ms))
  defp reserve(ctx, bytes), do: StorageReservations.reserve(ctx.inst, bytes, ctx.server)

  test "grants within the shown limit and refuses past it", %{inst: inst} = ctx do
    used(inst, 900 * @mb)
    assert {:ok, "r_" <> _, @used900, @gb} = reserve(ctx, 100 * @mb * 1024)
    # The first 100 MB is held: 1000 MB of 1024 used for the next.
    assert {:refused, @used1000, @gb} = reserve(ctx, 30 * @mb * 1024)
    assert {:ok, _, @used1000, @gb} = reserve(ctx, 24 * @mb * 1024)
    # The live reading writes the row.
    assert Repo.get(Instance, inst.id).disk_used_kb == 900 * @mb
  end

  test "a burst of album parts is refused once the sum exceeds", %{inst: inst} = ctx do
    used(inst, 900 * @mb)

    answers = for _ <- 1..8, do: reserve(ctx, 40 * @mb * 1024)
    assert Enum.count(answers, &match?({:ok, _, _, _}, &1)) == 3
    assert Enum.count(answers, &match?({:refused, _, _}, &1)) == 5
  end

  test "release gives the space back; an unknown id is fine", %{inst: inst} = ctx do
    used(inst, 900 * @mb)
    {:ok, id, _, _} = reserve(ctx, 100 * @mb * 1024)
    assert {:refused, _, _} = reserve(ctx, 100 * @mb * 1024)
    assert :ok = StorageReservations.release(inst, id, ctx.server)
    assert :ok = StorageReservations.release(inst, "r_nope", ctx.server)
    assert {:ok, _, @used900, _} = reserve(ctx, 100 * @mb * 1024)
  end

  test "a release drops the cached reading: the landed file counts at once", %{inst: inst} = ctx do
    used(inst, 900 * @mb)
    {:ok, id, _, _} = reserve(ctx, 100 * @mb * 1024)
    # The download landed: the disk now holds it.
    used(inst, 1000 * @mb)
    :ok = StorageReservations.release(inst, id, ctx.server)
    assert {:refused, @used1000, @gb} = reserve(ctx, 30 * @mb * 1024)
    assert length(HostStub.calls(:disk)) == 2
  end

  test "a server that does not answer is an error, not a crash", %{inst: inst} do
    assert {:error, {:exit, _}} = StorageReservations.reserve(inst, 1, :no_such_server)
    assert :ok = StorageReservations.release(inst, "r_x", :no_such_server)
  end

  test "a reserve that waited past hermes's 2 s is refused as late and holds nothing", %{inst: inst} do
    used(inst, 900 * @mb)
    late = :"late_#{System.unique_integer([:positive])}"
    start_supervised!({StorageReservations, name: late, late_ms: -1}, id: late)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :late} = StorageReservations.reserve(inst, 100 * @mb * 1024, late)
    end)

    assert %{pending: pending} = :sys.get_state(late).bots[inst.id]
    assert pending == %{}
  end

  test "a reservation not released expires after 5 minutes", %{inst: inst, clock: clock} = ctx do
    used(inst, 900 * @mb)
    {:ok, _, _, _} = reserve(ctx, 100 * @mb * 1024)
    later(clock, 4 * 60_000)
    assert {:refused, _, _} = reserve(ctx, 100 * @mb * 1024)
    later(clock, 61_000)
    assert {:ok, _, @used900, _} = reserve(ctx, 100 * @mb * 1024)
  end

  test "the live reading is reused for 5 s, then read again", %{inst: inst, clock: clock} = ctx do
    used(inst, 100 * @mb)
    reserve(ctx, 1)
    reserve(ctx, 1)
    assert HostStub.calls(:disk) == [inst.name]
    later(clock, 5_001)
    reserve(ctx, 1)
    assert HostStub.calls(:disk) == [inst.name, inst.name]
  end

  test "no limit always grants", %{inst: inst} = ctx do
    HostStub.set_disk(inst.name, :unknown)
    assert {:ok, _, 0, nil} = reserve(ctx, 10 * @gb * 1024)
    HostStub.set_disk(inst.name, {:ok, %{used_kb: 5, limit_kb: 0, files: 1, file_limit: 0}})
    later(ctx.clock, 6_000)
    assert {:ok, _, _, nil} = reserve(ctx, 10 * @gb * 1024)
  end

  test "a failed live reading is an error (hermes allows)", %{inst: inst} = ctx do
    HostStub.set_disk(inst.name, {:error, :boom})

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :boom} = reserve(ctx, 1)
    end)
  end

  test "before disk-apply (kernel still 1 GB): the kernel's limit is the one held to",
       %{inst: inst} = ctx do
    HostStub.set_disk(
      inst.name,
      {:ok, %{used_kb: 1000 * @mb, limit_kb: @gb, files: 1, file_limit: 100_000}}
    )

    assert {:refused, @used1000, @gb} = reserve(ctx, 30 * @mb * 1024)
  end
end
