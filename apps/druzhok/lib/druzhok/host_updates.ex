defmodule Druzhok.HostUpdates do
  @moduledoc """
  Every hour: checks that the host keeps its kernel and packages patched, and
  tells the operator (`DiskCheck.tell_operator/1`) when it does not. Each
  problem is reported at most once a day while it lasts.

  The host side is plain Ubuntu: unattended-upgrades installs security updates
  daily and `/etc/apt/apt.conf.d/52druzhok-auto-reboot` reboots at 23:00 UTC
  when one needs it, so a kernel fix is live within about a day (no Livepatch:
  it needs Ubuntu Pro). This module only watches that it all still happens:

    * `:upgrades_stale` — unattended-upgrades has not run for 2 days
      (`/var/lib/apt/periodic/upgrade-stamp`).
    * `:reboot_overdue` — a reboot has been pending for 3 days
      (`/var/run/reboot-required`), so the nightly reboot is not happening.
    * `:backup_stale` — the nightly off-site backup (`ops/druzhok-backup`)
      has not succeeded for 26 hours (`/var/lib/druzhok-backup/last-ok`).
      Only once that dir exists, i.e. backups were set up on this host.
    * `:mirror_stale` — the nightly copy of ruoc's backup bucket
      (`ops/backup-mirror`) has not succeeded for 26 hours
      (`/var/lib/backup-mirror/last-ok`). It also fails when ruoc's own
      backup is older than that, so this watches the ruoc host's backup too.
    * `:root_image_stale` — the newest bot root image (`ops/build-root`,
      `/data/opt/root-<YYYYMMDD>`) was built more than 14 days ago, so the
      bots on it miss the security updates since: build one and roll it
      (CLAUDE.md). Only once an image exists. Nothing is flipped on its own.

  Both are readable by the `druzhok` user. On a machine with no
  `/var/lib/apt/periodic` (dev, tests) it does nothing. Runs only where
  druzhok.service serves (`DruzhokWeb.Application`), so there is one sender.
  """

  use GenServer
  require Logger
  alias Druzhok.DiskCheck

  @every_ms 60 * 60 * 1000
  @first_ms 5 * 60 * 1000
  @report_every_s 24 * 3600
  @upgrades_max_age_s 2 * 24 * 3600
  @reboot_max_age_s 3 * 24 * 3600
  @backup_max_age_s 26 * 3600
  @root_image_max_age_s 14 * 24 * 3600

  @defaults %{
    periodic_dir: "/var/lib/apt/periodic",
    reboot_required: "/var/run/reboot-required",
    backup_dir: "/var/lib/druzhok-backup",
    mirror_dir: "/var/lib/backup-mirror",
    roots_dir: "/data/opt"
  }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    paths = Map.merge(@defaults, Map.new(Keyword.get(opts, :paths, [])))
    Process.send_after(self(), :check, Keyword.get(opts, :first_ms, @first_ms))
    {:ok, %{paths: paths, reported: %{}, every_ms: Keyword.get(opts, :every_ms, @every_ms)}}
  end

  @impl true
  def handle_info(:check, state) do
    state =
      try do
        run(state, System.os_time(:second))
      rescue
        e ->
          Logger.error("[host-updates] check failed: #{Exception.message(e)}")
          state
      end

    Process.send_after(self(), :check, state.every_ms)
    {:noreply, state}
  end

  @doc false
  def run(state, now) do
    if File.dir?(state.paths.periodic_dir) do
      problems = problems(facts(state.paths), now)
      Enum.reduce(problems, state, fn {kind, text}, acc -> report(acc, kind, now, text) end)
    else
      state
    end
  end

  @doc """
  The problems in `facts`, as `[{kind, text}]`. `facts` holds unix times
  (`:upgrade_stamp`, `:reboot_required`), nil when the file is absent.
  """
  def problems(facts, now) do
    [
      case facts.upgrade_stamp do
        nil ->
          {:upgrades_stale, "Автообновления сервера не запускались: нет upgrade-stamp."}

        t when now - t > @upgrades_max_age_s ->
          {:upgrades_stale,
           "Автообновления сервера не запускались #{days(now - t)} дн. " <>
             "Проверь: systemctl status unattended-upgrades apt-daily-upgrade.timer"}

        _ ->
          nil
      end,
      case facts.reboot_required do
        t when is_integer(t) and now - t > @reboot_max_age_s ->
          {:reboot_overdue,
           "Сервер ждёт перезагрузки #{days(now - t)} дн., ночная перезагрузка не сработала. " <>
             "См. /var/run/reboot-required.pkgs и /etc/apt/apt.conf.d/52druzhok-auto-reboot"}

        _ ->
          nil
      end,
      stale(
        Map.get(facts, :backup_ok, :off),
        now,
        :backup_stale,
        "Резервная копия",
        "druzhok-backup.service"
      ),
      stale(
        Map.get(facts, :mirror_ok, :off),
        now,
        :mirror_stale,
        "Копия резервных копий ruoc",
        "backup-mirror.service"
      ),
      case Map.get(facts, :root_image, :off) do
        {date, t} when is_integer(t) and now - t > @root_image_max_age_s ->
          {:root_image_stale,
           "Образ корня ботов root-#{date} собран #{days(now - t)} дн. назад: " <>
             "собери новый (sudo ops/build-root) и переведи ботов по одному (ops/druzhok set <bot> root_image=<дата>)."}

        _ ->
          nil
      end
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp stale(:off, _now, _kind, _what, _unit), do: nil

  defp stale(nil, _now, kind, what, unit),
    do: {kind, "#{what}: ещё ни разу не прошла. journalctl -u #{unit}"}

  defp stale(t, now, kind, what, unit) when now - t > @backup_max_age_s,
    do: {kind, "#{what}: не проходила #{div(now - t, 3600)} ч. journalctl -u #{unit}"}

  defp stale(_t, _now, _kind, _what, _unit), do: nil

  defp facts(paths) do
    %{
      upgrade_stamp: mtime(Path.join(paths.periodic_dir, "upgrade-stamp")),
      reboot_required: mtime(paths.reboot_required),
      backup_ok: last_ok(paths.backup_dir),
      mirror_ok: last_ok(paths.mirror_dir),
      root_image: newest_root_image(paths.roots_dir)
    }
  end

  @doc false
  # The newest `root-<YYYYMMDD>` image as `{date, unix time of that day}`, by
  # its name (the build date); `:off` when there is none.
  def newest_root_image(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.flat_map(fn name ->
          with "root-" <> date <- name,
               true <- date =~ ~r/\A[0-9]{8}\z/,
               {:ok, day} <- Date.from_iso8601(String.replace(date, ~r/(\d{4})(\d{2})(\d{2})/, "\\1-\\2-\\3")) do
            [{date, day |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()}]
          else
            _ -> []
          end
        end)
        |> Enum.max_by(&elem(&1, 0), fn -> :off end)

      _ ->
        :off
    end
  end

  defp last_ok(dir),
    do: if(File.dir?(dir), do: mtime(Path.join(dir, "last-ok")), else: :off)

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: t}} -> t
      _ -> nil
    end
  end

  defp report(state, kind, now, text) do
    case state.reported[kind] do
      last when is_integer(last) and now - last < @report_every_s ->
        state

      _ ->
        Logger.warning("[host-updates] #{text}")
        DiskCheck.tell_operator(text)
        %{state | reported: Map.put(state.reported, kind, now)}
    end
  end

  defp days(seconds), do: div(seconds, 24 * 3600)
end
