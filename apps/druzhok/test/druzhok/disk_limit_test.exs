defmodule Druzhok.DiskLimitTest do
  # async: false — global settings rows and the Host stub.
  use ExUnit.Case, async: false

  import Druzhok.BotFixtures
  import Ecto.Query, only: [from: 2]
  alias Druzhok.{DiskLimit, HostStub, Instance, Repo, Settings}

  @keys ~w(bot_disk_mb bot_disk_files bot_disk_reserve_mb disk_quota_seen disk_quota)

  setup do
    clear = fn -> Repo.delete_all(from(s in Settings, where: s.key in ^@keys)) end
    clear.()
    on_exit(clear)
    :ok
  end

  describe "bot_disk_mb" do
    test "unset is 1024, a number is itself" do
      assert Settings.bot_disk_mb() == 1024
      Settings.set("bot_disk_mb", "2048")
      assert Settings.bot_disk_mb() == 2048
    end

    test "only the exact word off turns it off; a typo is the default" do
      Settings.set("bot_disk_mb", "off")
      assert Settings.bot_disk_mb() == :off

      for typo <- ["of", "OFF", "0", "-5", "1gb", " off"] do
        Settings.set("bot_disk_mb", typo)
        assert Settings.bot_disk_mb() == 1024, "#{inspect(typo)} must not remove the limit"
      end
    end

    test "bot_disk_files is a positive integer, default 100000" do
      assert Settings.bot_disk_files() == 100_000
      Settings.set("bot_disk_files", "nope")
      assert Settings.bot_disk_files() == 100_000
      Settings.set("bot_disk_files", "5000")
      assert Settings.bot_disk_files() == 5000
    end
  end

  describe "limit" do
    test "the override wins and the file cap scales with it" do
      assert DiskLimit.limit(1024, 100_000, nil) == {1024, 100_000}
      assert DiskLimit.limit(1024, 100_000, 2048) == {2048, 200_000}
      assert DiskLimit.limit(1024, 100_000, 512) == {512, 50_000}
      assert DiskLimit.limit(1024, 100_000, 1) == {1, 97}
      assert DiskLimit.limit(1024, 1, 1) == {1, 1}
    end

    test "off is off for every bot, an override included" do
      assert DiskLimit.limit(:off, 100_000, nil) == :off
      assert DiskLimit.limit(:off, 100_000, 4096) == :off
    end

    test "reads the settings and the row" do
      Settings.set("bot_disk_mb", "2000")
      Settings.set("bot_disk_files", "1000")
      assert DiskLimit.limit(nil) == {2000, 1000}
      assert DiskLimit.limit(%Instance{disk_mb: 4000}) == {4000, 2000}
      Settings.set("bot_disk_mb", "off")
      assert DiskLimit.limit(%Instance{disk_mb: 4000}) == :off
    end
  end

  test "apply sets the row's enforced limit through the host" do
    HostStub.use()
    inst = relay_instance(%{disk_mb: 3072})
    assert :ok = DiskLimit.apply(inst)
    assert DiskLimit.enforced_by_name(inst.name) == {3328, 325_000}
    assert DiskLimit.enforced_by_name("no-such-bot") == {1280, 125_000}
    Settings.set("bot_disk_mb", "off")
    assert :ok = DiskLimit.apply(inst)

    assert HostStub.quota_calls() == [{inst.name, 3328, 325_000}, {inst.name, :off, 0}]
  end

  describe "the reserve" do
    test "bot_disk_reserve_mb: unset 256, 0 is none, a typo is the default" do
      assert Settings.bot_disk_reserve_mb() == 256
      Settings.set("bot_disk_reserve_mb", "0")
      assert Settings.bot_disk_reserve_mb() == 0
      assert DiskLimit.enforced(nil) == {1024, 100_000}
      Settings.set("bot_disk_reserve_mb", "-5")
      assert Settings.bot_disk_reserve_mb() == 256
      Settings.set("bot_disk_reserve_mb", "512")
      assert DiskLimit.enforced(nil) == {1536, 150_000}
    end

    test "enforced adds the reserve and scales the file cap; off stays off" do
      assert DiskLimit.enforced({1024, 100_000}, 256) == {1280, 125_000}
      assert DiskLimit.enforced({2048, 200_000}, 256) == {2304, 225_000}
      assert DiskLimit.enforced(:off, 256) == :off
    end

    test "shown takes the reserve off only when the kernel holds the enforced limits" do
      gb = 1024 * 1024
      r = %{used_kb: 10, limit_kb: gb + 256 * 1024, files: 1, file_limit: 125_000}
      inst = %Instance{}
      assert DiskLimit.shown(r, inst) == %{r | limit_kb: gb, file_limit: 100_000}
      assert DiskLimit.matches?(r, inst)

      old = %{r | limit_kb: gb, file_limit: 100_000}
      assert DiskLimit.shown(old, inst) == old
      refute DiskLimit.matches?(old, inst)

      # Size right, files wrong: not the enforced limits.
      refute DiskLimit.matches?(%{r | file_limit: 100_000}, inst)

      none = %{r | limit_kb: 0, file_limit: 0}
      assert DiskLimit.shown(none, inst) == none
      refute DiskLimit.matches?(none, inst)
      assert DiskLimit.pct(DiskLimit.shown(none, inst)) == nil

      # The reserve raised without disk-apply: the kernel's 1280 MB holds a
      # reserve too; the shown limit stays 1 GB, never more.
      Settings.set("bot_disk_reserve_mb", "512")
      refute DiskLimit.matches?(r, inst)
      assert DiskLimit.shown(r, inst) == %{r | limit_kb: gb, file_limit: 100_000}
      # A kernel limit below the shown one is what is shown.
      low = %{r | limit_kb: 512 * 1024, file_limit: 50_000}
      assert DiskLimit.shown(low, inst) == low
      Settings.set("bot_disk_reserve_mb", "256")

      Settings.set("bot_disk_mb", "off")
      assert DiskLimit.matches?(none, inst)
      refute DiskLimit.matches?(r, inst)
      assert DiskLimit.shown(r, inst) == r
    end

    test "reserve_free_kb: what is left of the reserve, nil without one on the disk" do
      gb = 1024 * 1024
      enf = gb + 256 * 1024
      inst = %Instance{}
      r = %{used_kb: 10, limit_kb: enf, files: 1, file_limit: 125_000}
      assert DiskLimit.reserve_free_kb(r, inst) == 256 * 1024
      assert DiskLimit.reserve_free_kb(%{r | used_kb: gb + 1024}, inst) == 255 * 1024
      assert DiskLimit.reserve_free_kb(%{r | used_kb: enf + 5}, inst) == 0
      assert DiskLimit.reserve_free_kb(%{r | limit_kb: gb, file_limit: 100_000}, inst) == nil
      Settings.set("bot_disk_reserve_mb", "0")
      assert DiskLimit.reserve_free_kb(%{r | limit_kb: gb, file_limit: 100_000}, inst) == nil
    end

    test "the cabinet's line and the list column show the shown limit" do
      at = ~U[2026-11-21 10:00:00Z]

      inst = %Instance{
        disk_used_kb: 512 * 1024,
        disk_limit_kb: 1280 * 1024,
        disk_files: 1,
        disk_file_limit: 125_000,
        disk_checked_at: at
      }

      assert DiskLimit.usage_line(inst) == "512 МБ из 1 ГБ"
      assert DiskLimit.short(inst) == "512 МБ/1 ГБ 50%"
    end
  end

  test "Host.Process has no quotas: unknown, and no sudo" do
    assert Druzhok.Host.Process.quota("x", 1024, 100) == :unknown
    assert Druzhok.Host.Process.quota("x", :off, 0) == :unknown
    assert Druzhok.Host.Process.disk_all() == :unknown
    assert Druzhok.Host.Process.disk("x") == :unknown
  end

  test "Host.Systemd reads one bot's line" do
    assert Druzhok.Host.Systemd.parse_disk("587268|1310720|1398|125000\n") ==
             {:ok, %{used_kb: 587_268, limit_kb: 1_310_720, files: 1398, file_limit: 125_000}}

    assert Druzhok.Host.Systemd.parse_disk("-\n") == :off
    assert {:error, {:unreadable, _}} = Druzhok.Host.Systemd.parse_disk("1|2|x|4")
    assert {:error, {:unreadable, _}} = Druzhok.Host.Systemd.parse_disk("1|2|3")
  end

  # Contract C3, as druzhok-ctl storage-gc passes it on (the job's stderr merged).
  test "Host.Systemd reads storage gc's answer by exit code" do
    alias Druzhok.Host.Systemd, as: S
    ok = ~s({"ok": true, "freed_bytes": 157286400, "by_place": {"staging": 157286400, "retained": 0, "scratch": 0}})

    assert {:ok, %{"freed_bytes" => 157_286_400}} = S.parse_storage_gc("some warning\n" <> ok <> "\n", 0)
    assert S.parse_storage_gc(~s({"ok": false, "error": "gateway_running"}\n), 3) == {:skipped, :gateway_running}
    assert S.parse_storage_gc(~s({"ok": false, "error": "busy"}\n), 4) == {:skipped, :busy}
    assert S.parse_storage_gc(~s({"ok": false, "error": "no_storage_gc"}\n), 5) == {:skipped, :no_storage_gc}

    assert S.parse_storage_gc(~s({"ok": false, "error": "OSError"}\n), 1) ==
             {:error, {1, "OSError"}}

    # RuntimeMaxSec hit, or a druzhok-ctl refusal: no JSON.
    assert {:error, {1, "druzhok-ctl: no such bot: x"}} = S.parse_storage_gc("druzhok-ctl: no such bot: x\n", 1)
    assert {:error, {0, _}} = S.parse_storage_gc("not json", 0)
    assert Druzhok.Host.Process.storage_gc("x") == :unknown
  end

  describe "readings" do
    test "pct is the higher of size and files; a limit of 0 does not divide" do
      assert DiskLimit.pct(%{used_kb: 512, limit_kb: 1024, files: 90, file_limit: 100}) == 90.0
      assert DiskLimit.pct(%{used_kb: 1000, limit_kb: 1000, files: 1, file_limit: 100}) == 100.0
      assert DiskLimit.pct(%{used_kb: 5, limit_kb: 0, files: 5, file_limit: 0}) == nil
      assert DiskLimit.pct(%{used_kb: nil, limit_kb: nil, files: nil, file_limit: nil}) == nil
      assert DiskLimit.pct(%{used_kb: 5, limit_kb: 10, files: 5, file_limit: 0}) == 50.0
    end

    test "sizes, counts and plurals in Russian" do
      assert DiskLimit.size(245 * 1024) == "245 МБ"
      assert DiskLimit.size(0) == "0 МБ"
      assert DiskLimit.size(1024 * 1024) == "1 ГБ"
      assert DiskLimit.size(1536 * 1024) == "1,5 ГБ"
      assert DiskLimit.count(85_000) == "85 000"
      assert DiskLimit.count(100_000) == "100 000"
      assert DiskLimit.count(1_234_567) == "1 234 567"
      assert DiskLimit.count(42) == "42"

      assert Enum.map([1, 2, 5, 11, 21, 22, 112], &DiskLimit.files_word/1) ==
               ~w(файл файла файлов файлов файл файла файлов)
    end

    test "the cabinet's line shows whichever is fuller, nothing before a check or without a limit" do
      at = ~U[2026-11-21 10:00:00Z]
      base = %Instance{disk_limit_kb: 1024 * 1024, disk_file_limit: 100_000, disk_checked_at: at}

      assert DiskLimit.usage_line(%{base | disk_used_kb: 245 * 1024, disk_files: 100}) ==
               "245 МБ из 1 ГБ"

      assert DiskLimit.usage_line(%{base | disk_used_kb: 245 * 1024, disk_files: 85_000}) ==
               "85 000 файлов из 100 000"

      assert DiskLimit.usage_line(%{base | disk_used_kb: 1, disk_files: 1, disk_checked_at: nil}) ==
               nil

      assert DiskLimit.usage_line(%Instance{
               disk_used_kb: 5,
               disk_limit_kb: 0,
               disk_files: 1,
               disk_file_limit: 0,
               disk_checked_at: at
             }) == nil
    end

    test "the list column says «без лимита» only while quotas are on" do
      at = ~U[2026-11-21 10:00:00Z]

      none = %Instance{
        disk_used_kb: 5,
        disk_limit_kb: 0,
        disk_files: 1,
        disk_file_limit: 0,
        disk_checked_at: at
      }

      assert DiskLimit.short(none) == "-"
      Settings.set("disk_quota_seen", "1")
      Settings.set("disk_quota", "on")
      assert DiskLimit.short(none) == "без лимита"
      assert DiskLimit.short(%Instance{}) == "-"

      assert DiskLimit.short(%{none | disk_used_kb: 512 * 1024, disk_limit_kb: 1024 * 1024}) ==
               "512 МБ/1 ГБ 50%"
    end
  end
end
