defmodule Druzhok.Ops.DruzhokCtlGvisorTest do
  @moduledoc """
  A bot in its own gVisor sandbox (gVisor phase 3) in `ops/druzhok-ctl`: the
  whole script with its root check off, every path below a temp dir, and
  runsc, flock, ip, systemctl, tenant-fs and sqlite-copy stubbed, each call
  logged to `calls`. Files in the dir steer the stubs: `runsc_state` (what
  `runsc state` answers; absent = no container), `runsc_ps`, `lock_busy`
  (flock fails), `active-<unit>` (systemctl is-active), `addr_ok` (the netns
  already has its address and routes), `tenant_fs_answer`.
  """
  use ExUnit.Case, async: true

  @ctl Path.expand("../../../../ops/druzhok-ctl", __DIR__)

  @passwd "root:x:0:0::/root:/bin/bash\n" <>
            "bot-kot:x:990:990::/data/tenants/kot:/usr/sbin/nologin\n"

  @gv_env ~s(TELEGRAM_WEBHOOK_PORT="20005"\nBOT_NET_ADDR="10.78.0.5"\nBOT_ROOT="20261201"\nBOT_RUNTIME="gvisor"\n)
  @native_env ~s(TELEGRAM_WEBHOOK_PORT="20005"\nBOT_NET_ADDR="10.78.0.5"\nBOT_ROOT="20261201"\n)

  setup do
    dir = Path.join(System.tmp_dir!(), "ctl-gv-#{System.unique_integer([:positive])}")
    for d <- ~w(envs units netns bin tenants/kot run cg), do: File.mkdir_p!(Path.join(dir, d))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # A root image as build-root makes it for gvisor: every mount target, tini,
  # the resolver and hermes links.
  defp image(dir, opts \\ []) do
    img = Path.join(dir, "opt/root-20261201")

    for d <- ~w(data run var/backups tmp var/tmp usr/local/lib/bot-tools usr/local/bin usr/bin etc opt),
        do: File.mkdir_p!(Path.join(img, d))

    for f <- ~w(usr/local/bin/soffice usr/local/bin/libreoffice etc/passwd etc/group),
        do: File.write!(Path.join(img, f), "")

    unless opts[:no_tini] do
      File.write!(Path.join(img, "usr/bin/tini"), "#!/bin/sh\n")
      File.chmod!(Path.join(img, "usr/bin/tini"), 0o755)
    end

    File.ln_s!("/run/systemd/resolve/stub-resolv.conf", Path.join(img, "etc/resolv.conf"))
    File.ln_s!("/data/opt/hermes", Path.join(img, "opt/hermes"))
    img
  end

  defp tool(dir, name, body) do
    path = Path.join([dir, "bin", name])
    File.write!(path, "#!/usr/bin/env bash\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end

  defp gctl(dir, args, opts \\ []) do
    calls = Path.join(dir, "calls")
    for d <- ~w(envs units netns bin tenants/kot run cg), do: File.mkdir_p!(Path.join(dir, d))
    File.write!(Path.join(dir, "envs/kot.env"), Keyword.get(opts, :env, @gv_env))
    File.write!(Path.join(dir, "cgroup"), "0::" <> Keyword.get(opts, :cgroup, "/system.slice/system-hermes.slice/hermes@kot.service") <> "\n")
    if opts[:runsc] != false, do: runsc(dir)

    tool(dir, "tenant-fs", """
    echo "tenant-fs $(cat)" >> #{calls}
    cat #{dir}/tenant_fs_answer 2>/dev/null || echo '{"jobs": [{"ok": true, "results": [{"ok": false, "error": "enoent"}, {"ok": true}, {"ok": true}]}]}'
    """)

    # sqlite_copy_mode plays a bot that does more than copy: keeps the copy
    # (a second name stands for an open fd), or leaves a link or a FIFO.
    tool(dir, "sqlite-copy", """
    echo "sqlite-copy $*" >> #{calls}
    case "$(cat #{dir}/sqlite_copy_mode 2>/dev/null)" in
      held) printf 'SQLite format 3' > "$4"; ln -f "$4" #{dir}/held ;;
      link) ln -s #{dir}/victim.db "$4" ;;
      fifo) mkfifo "$4" ;;
      sparse) printf 'SQLite format 3' > "$4"; truncate -s 1G "$4" ;;
      *) printf 'SQLite format 3' > "$4" ;;
    esac
    """)

    tool(dir, "timeout", ~s(while [ $# -gt 0 ] && { [ "${1#-}" != "$1" ] || [ -z "${1//[0-9]/}" ]; }; do shift; done; exec "$@"))

    tool(dir, "systemd-run", ~s(echo "systemd-run $*" >> #{calls}; [ ! -e /dev/fd/8 ] || echo "systemd-run holds fd 8" >> #{calls}))

    script =
      File.read!(@ctl)
      # the PATH a root run pins; the stubs here are found on the test PATH
      |> String.replace(~r/^export PATH=.*$/m, "")
      |> String.replace(~S<[ "$(id -u)" -eq 0 ] || die "must run as root">, "")
      |> String.replace("TENANTS=/data/tenants", "TENANTS=#{dir}/tenants")
      |> String.replace("ENVDIR=/etc/druzhok", "ENVDIR=#{dir}/envs")
      |> String.replace("UNIT_DIR=/etc/systemd/system", "UNIT_DIR=#{dir}/units")
      |> String.replace("NFT_MEMBERS=/etc/nftables.d/druzhok.zz-members.nft", "NFT_MEMBERS=#{dir}/nft/members.nft")
      |> String.replace("NETNS_DIR=/run/netns", "NETNS_DIR=#{dir}/netns")
      |> String.replace("ROOTS_DIR=/data/opt", "ROOTS_DIR=#{dir}/opt")
      |> String.replace("ROOT_STATE=/var/lib/bot-root", "ROOT_STATE=#{dir}/bot-root")
      |> String.replace("RUNSC=/usr/local/lib/runsc/runsc", "RUNSC=#{dir}/bin/runsc")
      |> String.replace("SANDBOX_DIR=/run/bot-sandbox", "SANDBOX_DIR=#{dir}/run/bot-sandbox")
      |> String.replace("CPU_BOOST_DIR=/run/bot-cpu-boost", "CPU_BOOST_DIR=#{dir}/run/bot-cpu-boost")
      |> String.replace("CGROUP_ROOT=/sys/fs/cgroup", "CGROUP_ROOT=#{dir}/cgfs")
      |> String.replace("SANDBOX_STAGE=/data/sandbox-stage", "SANDBOX_STAGE=#{dir}/sandbox-stage")
      |> String.replace("TENANT_FS=/usr/local/lib/druzhok/tenant-fs", "TENANT_FS=#{dir}/bin/tenant-fs")
      |> String.replace("SQLITE_COPY=/usr/local/lib/druzhok/sqlite-copy", "SQLITE_COPY=#{dir}/bin/sqlite-copy")
      |> String.replace("PYTHON=/usr/bin/python3", "PYTHON=python3")
      |> String.replace(~s(DB_COPY_DESTS="/data/backup-stage/ /data/backups/ /data/.smoke-copy."), ~s(DB_COPY_DESTS="#{dir}/out/"))
      |> String.replace("HOST_LOCK_WAIT=60", "HOST_LOCK_WAIT=#{Keyword.get(opts, :wait, 2)}")
      |> String.replace("SANDBOX_STOP_WAIT=85", "SANDBOX_STOP_WAIT=#{Keyword.get(opts, :wait, 2)}")
      |> String.replace("/proc/self/cgroup", "#{dir}/cgroup")
      |> String.replace("rm -rf --one-file-system --", "rm -rf --")
      |> String.replace("env -i PATH=/usr/bin:/bin timeout", "env -i PATH=#{dir}/bin:/usr/bin:/bin timeout")

    stdin = Path.join(dir, "stdin")
    File.write!(stdin, Keyword.get(opts, :stdin, ""))

    stubs = """
    id() { echo 990; }
    getent() { printf '%s' '#{@passwd}'; }
    chown() { echo "chown $*" >> #{calls}; }
    useradd() { :; }
    install() {
      local m=""
      while [ $# -gt 1 ]; do case "$1" in -m) m=$2; shift 2 ;; -o|-g) shift 2 ;; -d) shift ;; *) break ;; esac; done
      mkdir -p "${@: -1}"; [ -z "$m" ] || chmod "$m" "${@: -1}"
    }
    pkill() { echo "pkill $*" >> #{calls}; }
    pgrep() { return 1; }
    userdel() { echo "userdel $*" >> #{calls}; }
    nft() { :; }
    # Mounts are lines in `mounts`; `umount_busy` makes a plain umount fail,
    # `umount_stuck` makes the lazy one fail too.
    mount() { echo "mount $*" >> #{calls}; echo "${@: -1}" >> #{dir}/mounts; }
    umount() {
      echo "umount $*" >> #{calls}
      if [ "$1" = -l ]; then [ ! -f #{dir}/umount_stuck ] || return 1; shift
      else [ ! -f #{dir}/umount_busy ] || return 1; fi
      grep -vxF "$1" #{dir}/mounts > #{dir}/mounts.new || true; mv #{dir}/mounts.new #{dir}/mounts
    }
    mountpoint() { [ "$1" = -q ] && shift; grep -qxF "$1" #{dir}/mounts 2>/dev/null; }
    timeout() { while [ $# -gt 0 ] && { [ "${1#-}" != "$1" ] || [ -z "${1//[0-9]/}" ]; }; do shift; done; "$@"; }
    stat() { case "$2" in %u) echo 0 ;; %h) echo 1 ;; *) command stat "$@" ;; esac; }
    flock() {
      echo "flock $*" >> #{calls}
      [ -f #{dir}/lock_busy ] || return 0
      # lock_frees: how many more tries find it busy.
      if [ -f #{dir}/lock_frees ]; then
        local n; n=$(cat #{dir}/lock_frees)
        if [ "$n" -le 0 ]; then rm -f #{dir}/lock_busy; return 0; fi
        echo $((n - 1)) > #{dir}/lock_frees
      fi
      case " $* " in *" -w "*) sleep 0.2 ;; esac
      return 1
    }
    systemctl() {
      echo "systemctl $*" >> #{calls}
      if [ "$1" = is-active ]; then [ -f "#{dir}/active-$3" ]; return; fi
      # `activating`: the units list-units --state=activating names.
      if [ "$1" = list-units ]; then cat "#{dir}/activating" 2>/dev/null; return 0; fi
      # `quota`: the unit's CPUQuotaPerSecUSec (default 1s, CPUQuota=100%).
      if [ "$1" = show ] && [ "$3" = CPUQuotaPerSecUSec ]; then cat "#{dir}/quota" 2>/dev/null || echo 1s; return 0; fi
      if [ "$1" = show ] && [ "$3" = ActiveState ]; then
        if [ -f "#{dir}/active-$5" ]; then echo active; else echo inactive; fi
      fi
    }
    ip() {
      local q="$*"
      if [ -f #{dir}/addr_ok ]; then
        case "$q" in
          "-n kot -4 -o addr show dev eth0") echo "2: eth0    inet 10.78.0.5/32 scope global eth0"; return 0 ;;
          "-n kot -o link show dev eth0") echo "2: eth0@if7: <BROADCAST,UP,LOWER_UP> mtu 1500"; return 0 ;;
          "-n kot route show") printf '10.77.0.1 dev eth0 scope link \\ndefault via 10.77.0.1 dev eth0 \\n'; return 0 ;;
          "-n kot route show default") echo "default via 10.77.0.1 dev eth0 "; return 0 ;;
        esac
      fi
      case "$q" in *" show"*) return 0 ;; esac
      echo "ip $q" >> #{calls}
    }
    """

    {out, code} =
      System.cmd("bash", ["-c", stubs <> "{\n" <> script <> "\n} < #{stdin}", "druzhok-ctl" | args],
        stderr_to_stdout: true,
        env: [{"PATH", "#{dir}/bin:#{System.get_env("PATH")}"} | Keyword.get(opts, :env_vars, [])]
      )

    log = if File.exists?(calls), do: File.read!(calls) |> String.split("\n", trim: true), else: []
    {out, code, log}
  end

  # runsc: logs its arguments; `state` answers from runsc_state, `ps` from
  # runsc_ps, `exec` keeps the process.json, `run` keeps the bundle and says
  # whether it holds fd 9 (the lock); `kill` fails with kill_fails, and with
  # kill_stops the container is gone after it.
  defp runsc(dir) do
    calls = Path.join(dir, "calls")

    tool(dir, "runsc", """
    echo "runsc $*" >> #{calls}
    while [ "${1#--}" != "$1" ]; do shift; done
    case "$1" in
      state) [ -f #{dir}/runsc_state ] || exit 1; printf '{\\n  "id": "%s",\\n  "status": "%s"\\n}\\n' "$2" "$(cat #{dir}/runsc_state)" ;;
      ps) [ -f #{dir}/runsc_ps ] || exit 1; cat #{dir}/runsc_ps ;;
      exec) cp "$3" #{dir}/exec_process.json; echo "ran in the sandbox"
        out=$(grep -o '/var/backups/self/copy-[^"]*' "$3" || true)
        [ -z "$out" ] || printf 'SQLite format 3' > #{dir}/sandbox-stage/kot/${out##*/} ;;
      run) cp "$3/config.json" #{dir}/bundle.json; [ -e /dev/fd/9 ] && echo "runsc holds fd 9" >> #{calls} ;;
      kill) [ ! -f #{dir}/kill_fails ] || exit 1; [ ! -f #{dir}/kill_stops ] || rm -f #{dir}/runsc_state ;;
    esac
    exit 0
    """)
  end

  defp dropin_dir(dir), do: Path.join(dir, "units/hermes@kot.service.d")
  defp index_of(log, line), do: Enum.find_index(log, &(&1 == line))
  defp json(path), do: path |> File.read!() |> Jason.decode!()

  @gvisor_conf """
  [Service]
  ExecStartPre=+/usr/local/sbin/druzhok-ctl sandbox-pre %i
  ExecStart=
  ExecStart=+/usr/local/sbin/druzhok-ctl sandbox-run %i
  ExecStop=+/usr/local/sbin/druzhok-ctl sandbox-stop %i
  ExecStopPost=+/usr/local/sbin/druzhok-ctl sandbox-post %i
  TimeoutStopSec=90s
  NotifyAccess=all
  KillMode=mixed
  PrivateMounts=yes
  RootDirectory=
  TemporaryFileSystem=
  BindPaths=
  BindReadOnlyPaths=
  InaccessiblePaths=
  ReadWritePaths=
  ProtectSystem=no
  ProtectHome=no
  PrivateTmp=no
  PrivateDevices=no
  ProtectKernelTunables=no
  ProtectKernelModules=no
  ProtectClock=no
  ProtectHostname=no
  ProtectControlGroups=no
  ProtectProc=default
  PrivateIPC=no
  NoNewPrivileges=no
  RestrictSUIDSGID=no
  RestrictRealtime=no
  RestrictNamespaces=no
  LockPersonality=no
  SystemCallFilter=
  RestrictAddressFamilies=
  """

  # systemd 255 applies a unit's mounts to `+` commands too: the drop-in must
  # undo every sandbox setting of the base unit, or the helpers cannot even
  # be found (/usr/local/sbin is a tmpfs there).
  test "zz-gvisor.conf resets every sandbox setting of hermes@.service" do
    unit = File.read!(Path.expand("../../../../ops/hermes@.service", __DIR__))

    keys =
      Regex.scan(~r/^([A-Z][A-Za-z]+)=/m, unit, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()

    # How the unit runs, its resources, and two that `+` drops for certain
    # (CapabilityBoundingSet, SystemCallErrorNumber: no filter is left to use it).
    run_keys = ~w(Description After Wants Type NotifyAccess WatchdogSec User Group EnvironmentFile
                  Environment WorkingDirectory ExecStart Restart RestartSec TimeoutStartSec KillMode
                  MemoryMax MemoryHigh CPUQuota CPUWeight TasksMax WantedBy CapabilityBoundingSet
                  SystemCallErrorNumber)

    reset = @gvisor_conf |> String.split("\n", trim: true) |> Enum.map(&hd(String.split(&1, "=")))
    missing = (keys -- run_keys) -- reset
    assert missing == [], "zz-gvisor.conf leaves these as the base unit sets them: #{inspect(missing)}"
    assert "RootDirectory" in reset
  end

  describe "the unit" do
    test "a gvisor start writes zz-gvisor.conf, no root.conf, the bot's passwd, one daemon-reload", %{dir: dir} do
      image(dir)
      assert {out, 0, log} = gctl(dir, ~w(start kot))
      assert File.read!(Path.join(dropin_dir(dir), "zz-gvisor.conf")) == @gvisor_conf, out
      refute File.exists?(Path.join(dropin_dir(dir), "root.conf"))
      assert File.exists?(Path.join(dropin_dir(dir), "netns.conf"))
      assert File.read!(Path.join(dir, "bot-root/kot/passwd")) =~ "bot-kot:x:990:990::"
      assert index_of(log, "systemctl daemon-reload") < index_of(log, "systemctl start hermes@kot.service")

      File.rm!(Path.join(dir, "calls"))
      assert {_, 0, log} = gctl(dir, ~w(restart kot))
      refute "systemctl daemon-reload" in log
    end

    test "a native bot on its root moving to gvisor loses root.conf", %{dir: dir} do
      image(dir)
      assert {_, 0, _} = gctl(dir, ~w(start kot), env: @native_env)
      assert File.exists?(Path.join(dropin_dir(dir), "root.conf"))
      assert {_, 0, _} = gctl(dir, ~w(start kot))
      refute File.exists?(Path.join(dropin_dir(dir), "root.conf"))
      assert File.exists?(Path.join(dropin_dir(dir), "zz-gvisor.conf"))
    end

    test "gvisor without a root, without the netns, beside hermes-new.conf, or on an image without tini is refused",
         %{dir: dir} do
      for {env, msg, setup} <- [
            {~s(BOT_NET_ADDR="10.78.0.5"\nBOT_RUNTIME="gvisor"\n), "without BOT_ROOT", fn -> image(dir) end},
            {~s(BOT_ROOT="20261201"\nBOT_RUNTIME="gvisor"\n), "without BOT_NET_ADDR", fn -> :ok end},
            {@gv_env, "hermes-new.conf is there",
             fn ->
               File.mkdir_p!(dropin_dir(dir))
               File.write!(Path.join(dropin_dir(dir), "hermes-new.conf"), "[Service]\n")
             end},
            {@gv_env, "has no /usr/bin/tini",
             fn ->
               File.rm_rf!(dropin_dir(dir))
               File.rm!(Path.join(dir, "opt/root-20261201/usr/bin/tini"))
             end},
            {~s(BOT_NET_ADDR="10.78.0.5"\nBOT_ROOT="20261201"\nBOT_RUNTIME="kvm"\n), "neither native nor gvisor", fn -> :ok end}
          ] do
        setup.()
        File.rm(Path.join(dir, "calls"))
        assert {out, 1, log} = gctl(dir, ~w(start kot), env: env)
        assert out =~ msg
        refute "systemctl start hermes@kot.service" in log
        refute File.exists?(Path.join(dropin_dir(dir), "zz-gvisor.conf"))
      end
    end

    test "leaving gvisor while the sandbox runs: create keeps the drop-in, a start stops first", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      File.write!(Path.join(dir, "active-hermes@kot.service"), "")
      File.rm!(Path.join(dir, "calls"))

      assert {out, 0, _} = gctl(dir, ~w(create kot), env: @native_env)
      assert out =~ "leaves gvisor at its next stop"
      assert File.exists?(Path.join(dropin_dir(dir), "zz-gvisor.conf"))

      assert {_, 0, log} = gctl(dir, ~w(restart kot), env: @native_env)
      stop = index_of(log, "systemctl stop hermes@kot.service")
      assert stop < index_of(log, "systemctl start hermes@kot.service")
      refute "systemctl restart hermes@kot.service" in log
    end

    test "back to native with the unit down: the drop-in and the bundle go, the lock file stays", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      File.mkdir_p!(Path.join(dir, "run/bot-sandbox/kot"))
      File.mkdir_p!(Path.join(dir, "run/bot-sandbox/kotx"))
      File.write!(Path.join(dir, "run/bot-sandbox/kot.lock"), "")

      File.write!(Path.join(dir, "mounts"), "#{dir}/run/bot-sandbox/kot/rootfs\n")
      assert {_, 0, log} = gctl(dir, ~w(start kot), env: @native_env)
      assert "umount #{dir}/run/bot-sandbox/kot/rootfs" in log
      refute File.exists?(Path.join(dropin_dir(dir), "zz-gvisor.conf"))
      assert File.exists?(Path.join(dropin_dir(dir), "root.conf"))
      refute File.exists?(Path.join(dir, "run/bot-sandbox/kot"))
      assert File.exists?(Path.join(dir, "run/bot-sandbox/kotx"))
      assert File.exists?(Path.join(dir, "run/bot-sandbox/kot.lock"))
      assert Enum.any?(log, &String.ends_with?(&1, "delete --force bot-kot"))
    end

    test "destroy takes the drop-in, the bundle, the lock, the stage dir and the bot's root state", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      for d <- ~w(run/bot-sandbox/kot run/bot-sandbox/kotx sandbox-stage/kot sandbox-stage/kotx),
          do: File.mkdir_p!(Path.join(dir, d))

      File.write!(Path.join(dir, "run/bot-sandbox/kot.lock"), "")
      File.write!(Path.join(dir, "bot-root/kot/hermes-tree"), "/data/opt/hermes-1\n")
      File.write!(Path.join(dir, "mounts"), "#{dir}/run/bot-sandbox/kot/rootfs\n#{dir}/run/bot-sandbox/kot/ovl\n")

      assert {_, 0, log} = gctl(dir, ~w(destroy kot))
      assert "umount #{dir}/run/bot-sandbox/kot/rootfs" in log
      assert File.read!(Path.join(dir, "mounts")) == ""
      assert index_of(log, "systemctl stop hermes@kot.service") < index_of(log, "userdel bot-kot")
      refute File.exists?(dropin_dir(dir))
      for gone <- ~w(run/bot-sandbox/kot run/bot-sandbox/kot.lock sandbox-stage/kot bot-root/kot),
          do: refute(File.exists?(Path.join(dir, gone)), gone)

      for kept <- ~w(run/bot-sandbox/kotx sandbox-stage/kotx), do: assert(File.exists?(Path.join(dir, kept)), kept)
    end

    test "a native bot's leaving its root keeps update-hermes's hermes-tree", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot), env: @native_env)
      File.write!(Path.join(dir, "bot-root/kot/hermes-tree"), "/data/opt/hermes-1\n")
      assert {_, 0, _} = gctl(dir, ~w(start kot), env: ~s(BOT_NET_ADDR="10.78.0.5"\n))
      refute File.exists?(Path.join(dir, "bot-root/kot/passwd"))
      assert File.exists?(Path.join(dir, "bot-root/kot/hermes-tree"))
    end
  end

  describe "start CPU boost (BOT_START_CPU_BOOST)" do
    @boost_env @gv_env <> ~s(BOT_START_CPU_BOOST="200"\n)

    defp cpu_max(dir, value \\ nil) do
      f = Path.join(dir, "cgfs/system.slice/system-hermes.slice/hermes@kot.service/cpu.max")
      if value, do: (File.mkdir_p!(Path.dirname(f)); File.write!(f, value)), else: File.read!(f)
    end

    test "on: create writes cpu-boost.conf (boost may not fail a start, restore may); off: it goes", %{dir: dir} do
      image(dir)
      assert {out, 0, _} = gctl(dir, ~w(create kot), env: @boost_env, stdin: @boost_env)
      conf = File.read!(Path.join(dropin_dir(dir), "cpu-boost.conf"))
      assert conf =~ "ExecStartPre=-+/usr/local/sbin/druzhok-ctl cpu-boost %i", out
      assert conf =~ "ExecStartPost=+/usr/local/sbin/druzhok-ctl cpu-restore %i"

      assert {_, 0, _} = gctl(dir, ~w(create kot), stdin: @gv_env)
      refute File.exists?(Path.join(dropin_dir(dir), "cpu-boost.conf"))
      assert File.exists?(Path.join(dropin_dir(dir), "zz-gvisor.conf"))
    end

    test "switched off while the unit starts or runs: drop-in and record stay until it is down", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(create kot), env: @boost_env, stdin: @boost_env)
      File.mkdir_p!(Path.join(dir, "run/bot-cpu-boost"))
      File.write!(Path.join(dir, "run/bot-cpu-boost/kot"), "100000 200000 100000\n")
      File.write!(Path.join(dir, "active-hermes@kot.service"), "")
      assert {_, 0, _} = gctl(dir, ~w(create kot), stdin: @gv_env)
      assert File.exists?(Path.join(dropin_dir(dir), "cpu-boost.conf"))
      assert File.exists?(Path.join(dir, "run/bot-cpu-boost/kot"))

      File.rm!(Path.join(dir, "active-hermes@kot.service"))
      assert {_, 0, _} = gctl(dir, ~w(create kot), stdin: @gv_env)
      refute File.exists?(Path.join(dropin_dir(dir), "cpu-boost.conf"))
      refute File.exists?(Path.join(dir, "run/bot-cpu-boost/kot"))
    end

    test "a native bot never gets it", %{dir: dir} do
      image(dir)
      native = @native_env <> ~s(BOT_START_CPU_BOOST="200"\n)
      assert {_, 0, _} = gctl(dir, ~w(create kot), env: native, stdin: native)
      refute File.exists?(Path.join(dropin_dir(dir), "cpu-boost.conf"))
    end

    test "destroy takes it", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(create kot), env: @boost_env, stdin: @boost_env)
      assert File.exists?(Path.join(dropin_dir(dir), "cpu-boost.conf"))
      assert {_, 0, _} = gctl(dir, ~w(destroy kot), env: @boost_env)
      refute File.exists?(Path.join(dropin_dir(dir), "cpu-boost.conf"))
    end

    test "boost raises the unit's own cpu.max; restore puts it back", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      File.write!(Path.join(dir, "activating"), "hermes@kot.service loaded activating start x\n")
      assert {out, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert out =~ "raised to 200%"
      assert cpu_max(dir) == "200000 100000\n"

      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"
      refute File.exists?(Path.join(dir, "run/bot-cpu-boost/kot"))
      # Again: nothing raised, nothing to do.
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"
    end

    test "another bot starting (or waiting to restart): not raised", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      File.write!(Path.join(dir, "activating"), "hermes@kot.service loaded activating start-pre x\nhermes@mur.service loaded activating start x\n")
      assert {out, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert out =~ "1 other bot(s) starting"
      assert cpu_max(dir) == "100000 100000\n"
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"
    end

    test "never from outside the unit, never past 400 %, never without a quota", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      assert {out, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env, cgroup: "/system.slice/druzhok.service")
      assert out =~ "runs only in hermes@kot.service's own start"
      assert cpu_max(dir) == "100000 100000\n"

      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @gv_env <> ~s(BOT_START_CPU_BOOST="900"\n))
      assert cpu_max(dir) == "100000 100000\n"

      cpu_max(dir, "max 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert cpu_max(dir) == "max 100000\n"
    end

    test "a bot in a crash loop (auto-restart) is not starting: the boost still applies", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      File.write!(Path.join(dir, "activating"), "hermes@mur.service loaded activating auto-restart x\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert cpu_max(dir) == "200000 100000\n"
    end

    test "the unit's quota gone meanwhile: restore writes the value from before the raise, never fails", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      File.write!(Path.join(dir, "quota"), "infinity\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"
    end

    test "back to native, even while the unit is up: the drop-in goes with zz-gvisor.conf", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(create kot), env: @boost_env, stdin: @boost_env)
      File.rm!(Path.join(dropin_dir(dir), "zz-gvisor.conf"))
      File.write!(Path.join(dir, "active-hermes@kot.service"), "")
      native = @native_env <> ~s(BOT_START_CPU_BOOST="200"\n)
      assert {_, 0, _} = gctl(dir, ~w(create kot), env: native, stdin: native)
      refute File.exists?(Path.join(dropin_dir(dir), "cpu-boost.conf"))
    end

    test "a daemon-reload in between put the quota back already: restore leaves it", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      cpu_max(dir, "150000 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "150000 100000\n"
    end

    test "a raise left on cpu.max is never raised again, and restore puts the unit's own quota back", %{dir: dir} do
      cpu_max(dir, "200000 100000\n")
      assert {out, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert out =~ "cpu.max was 200000, not the unit's 100000: put back"
      assert cpu_max(dir) == "200000 100000\n"
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"

      # Another bot starting: no raise, but the leftover is still put back.
      cpu_max(dir, "200000 100000\n")
      File.write!(Path.join(dir, "activating"), "hermes@mur.service x\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"
      File.rm!(Path.join(dir, "activating"))

      # The base comes from systemd, whatever the state file says.
      cpu_max(dir, "150000 100000\n")
      File.write!(Path.join(dir, "quota"), "1.500000s\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert cpu_max(dir) == "300000 100000\n"
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "150000 100000\n"

      File.write!(Path.join(dir, "quota"), "500ms\n")
      cpu_max(dir, "50000 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"

      File.write!(Path.join(dir, "quota"), "infinity\n")
      cpu_max(dir, "max 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      assert cpu_max(dir) == "max 100000\n"
    end

    test "a run from outside the unit leaves a boost in progress alone", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      outside = [env: @boost_env, cgroup: "/system.slice/druzhok.service"]
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), outside)
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), outside)
      assert File.exists?(Path.join(dir, "run/bot-cpu-boost/kot"))
      assert cpu_max(dir) == "200000 100000\n"
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"
    end

    test "a record restore cannot read fails nothing and changes nothing", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      File.mkdir_p!(Path.join(dir, "run/bot-cpu-boost"))
      File.write!(Path.join(dir, "run/bot-cpu-boost/kot"), "")
      assert {_, 0, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert cpu_max(dir) == "100000 100000\n"
      refute File.exists?(Path.join(dir, "run/bot-cpu-boost/kot"))
    end

    test "restore that cannot write fails the start (never left raised)", %{dir: dir} do
      cpu_max(dir, "100000 100000\n")
      assert {_, 0, _} = gctl(dir, ~w(cpu-boost kot), env: @boost_env)
      f = Path.join(dir, "cgfs/system.slice/system-hermes.slice/hermes@kot.service/cpu.max")
      File.chmod!(f, 0o444)
      assert {out, 1, _} = gctl(dir, ~w(cpu-restore kot), env: @boost_env)
      assert out =~ "could not put back"
    end
  end

  describe "root-check" do
    test "a gvisor-ready image passes; each missing part is named", %{dir: dir} do
      img = image(dir)
      assert {"ok\n", 0, _} = gctl(dir, ~w(root-check 20261201))

      for {break, msg} <- [
            {fn -> File.rm!(Path.join(img, "usr/bin/tini")) end, "no /usr/bin/tini"},
            {fn -> File.rm_rf!(Path.join(img, "var/backups")) end, "no /var/backups"},
            {fn -> File.rm_rf!(Path.join(img, "var/tmp")) end, "no /var/tmp"},
            {fn -> File.rm!(Path.join(img, "etc/resolv.conf")) end, "resolv.conf"}
          ] do
        File.rm_rf!(img)
        image(dir)
        break.()
        assert {out, 1, _} = gctl(dir, ~w(root-check 20261201))
        assert out =~ msg
      end

      assert {out, 1, _} = gctl(dir, ~w(root-check 2026-12-01))
      assert out =~ "not a date"
      assert {out, 1, _} = gctl(dir, ~w(root-check 20250101))
      assert out =~ "no root image"
    end

    test "no runsc on the host: refused", %{dir: dir} do
      image(dir)
      assert {out, 1, _} = gctl(dir, ~w(root-check 20261201), runsc: false)
      assert out =~ "runsc is not installed"
    end
  end

  # What sandbox-pre leaves for sandbox-run: the bot's root overlay, mounted.
  defp mounted_rootfs(dir) do
    File.mkdir_p!(Path.join(dir, "run/bot-sandbox/kot/rootfs"))
    File.write!(Path.join(dir, "mounts"), "#{dir}/run/bot-sandbox/kot/rootfs\n")
  end

  describe "sandbox-run" do
    defp run_bundle(dir, opts \\ []) do
      image(dir)
      gctl(dir, ~w(start kot))
      File.rm(Path.join(dir, "calls"))

      env_vars = [
        {"HOME", "/data/tenants/kot/home"},
        {"PATH", "/opt/hermes/.venv/bin:/usr/local/bin:/usr/bin:/bin"},
        {"TELEGRAM_BOT_TOKEN", ~s(1:a"b\\c d)},
        {"HERMES_APP_DELIVERY", "1"},
        {"HERMES_APP_DELIVERY_URL", "http://10.77.0.1:4000/hooks/app-delivery"},
        {"NOTIFY_SOCKET", "/run/systemd/notify"},
        {"WATCHDOG_USEC", "120000000"},
        {"WATCHDOG_PID", "4242"},
        {"INVOCATION_ID", "abc"},
        {"JOURNAL_STREAM", "8:1"},
        {"BOT_START_CPU_BOOST", "200"}
      ]

      {out, code, log} = gctl(dir, ~w(sandbox-run kot), Keyword.put(opts, :env_vars, env_vars))
      {out, code, log}
    end

    test "writes the bundle from its own env and execs runsc holding the lock", %{dir: dir} do
      assert {out, 0, log} = run_bundle(dir)
      assert "flock -x -w 120 9" in log, out

      assert "runsc --root=/run/runsc --platform=systrap --network=sandbox --host-uds=open run --bundle #{dir}/run/bot-sandbox/kot bot-kot" in log

      assert "runsc holds fd 9" in log

      # A fresh overlay over the image, upper and work on a capped tmpfs of its
      # own, mounted by sandbox-run itself so runsc inherits it.
      d = "#{dir}/run/bot-sandbox/kot"
      tmpfs = index_of(log, "mount -t tmpfs -o size=64m,mode=0700,nosuid,nodev tmpfs #{d}/ovl")

      ovl =
        index_of(log, "mount -t overlay overlay -o lowerdir=#{dir}/opt/root-20261201,upperdir=#{d}/ovl/upper,workdir=#{d}/ovl/work #{d}/rootfs")

      run = Enum.find_index(log, &(&1 =~ " run --bundle "))
      assert tmpfs && ovl && tmpfs < ovl && ovl < run, inspect(log)
      assert index_of(log, "flock -x -w 120 9") < tmpfs
      assert File.stat!(d).mode |> Bitwise.band(0o777) == 0o700
      assert File.stat!("#{d}/ovl/upper").mode |> Bitwise.band(0o777) == 0o755
      b = json(Path.join(dir, "bundle.json"))

      # The per-start overlay sandbox-pre mounted, never the image itself.
      assert b["root"] == %{"path" => "#{dir}/run/bot-sandbox/kot/rootfs", "readonly" => false}
      assert b["hostname"] == "bot"
      assert b["process"]["args"] == ["/usr/bin/tini", "--", "/opt/hermes/.venv/bin/hermes", "gateway", "run"]
      assert b["process"]["user"] == %{"uid" => 990, "gid" => 990, "additionalGids" => []}
      assert b["process"]["cwd"] == "#{dir}/tenants/kot/workspace"
      assert b["process"]["noNewPrivileges"] == true
      assert Enum.all?(Map.values(b["process"]["capabilities"]), &(&1 == []))

      env = Map.new(b["process"]["env"], &(&1 |> String.split("=", parts: 2) |> List.to_tuple()))
      assert env["TELEGRAM_BOT_TOKEN"] == ~s(1:a"b\\c d)
      assert env["HERMES_APP_DELIVERY"] == "1"
      assert env["HERMES_APP_DELIVERY_URL"] == "http://10.77.0.1:4000/hooks/app-delivery"
      assert env["NOTIFY_SOCKET"] == "/run/systemd/notify"
      assert env["WATCHDOG_USEC"] == "120000000"
      assert env["PATH"] == "/opt/hermes/.venv/bin:/usr/local/bin:/usr/bin:/bin"
      assert env["USER"] == "bot-kot"
      for k <- ~w(WATCHDOG_PID INVOCATION_ID JOURNAL_STREAM SHLVL PWD _ BOT_START_CPU_BOOST), do: refute(Map.has_key?(env, k), k)

      assert b["linux"]["cgroupsPath"] == "/system.slice/system-hermes.slice/hermes@kot.service"
      assert %{"type" => "network", "path" => "#{dir}/netns/kot"} in b["linux"]["namespaces"]
      assert b["annotations"]["dev.gvisor.spec.mount.tenant.source"] == "#{dir}/tenants/kot"
      assert b["annotations"]["dev.gvisor.spec.mount.tenant.share"] == "shared"
      assert b["annotations"]["dev.gvisor.spec.mount.tenant.type"] == "bind"

      # Root's only: the bundle holds the bot's secrets (its dir is 0700).
      assert File.stat!(Path.join(dir, "run/bot-sandbox/kot/config.json")).mode |> Bitwise.band(0o777) == 0o600
    end

    # runsc makes a missing target on the root (shared by every bot): every
    # target is under a tmpfs mounted before it, under /dev, or in the image.
    test "every mount lands under an earlier tmpfs, in /dev, or on a target the image has", %{dir: dir} do
      assert {_, 0, _} = run_bundle(dir)
      mounts = json(Path.join(dir, "bundle.json"))["mounts"]
      img = Path.join(dir, "opt/root-20261201")

      Enum.reduce(mounts, ["/dev"], fn m, tmpfs ->
        dst = m["destination"]
        covered = Enum.any?(tmpfs, &String.starts_with?(dst, &1 <> "/"))
        assert covered or File.exists?(img <> dst), "#{dst} is neither covered nor in the image"
        refute dst == "/run/systemd", "the whole /run/systemd is bound"
        if m["type"] == "tmpfs", do: [dst | tmpfs], else: tmpfs
      end)

      by_dst = Map.new(mounts, &{&1["destination"], &1})
      assert by_dst["/data/tenants/kot"]["source"] == "#{dir}/tenants/kot"
      assert "rw" in by_dst["/data/tenants/kot"]["options"]
      assert "ro" in by_dst["/data/opt"]["options"]
      assert by_dst["/run/systemd/notify"]["source"] == "/run/systemd/notify"
      assert by_dst["/var/backups/self"]["source"] == "#{dir}/sandbox-stage/kot"
      assert by_dst["/tmp"]["options"] == ~w(nosuid nodev mode=1777 size=256m)
      assert by_dst["/dev/shm"]["type"] == "tmpfs"
      refute Enum.any?(mounts, &(&1["destination"] =~ "druzhok" or &1["source"] =~ ~r/druzhok/i))
    end

    test "update-hermes's hermes-tree picks the tree; a bad one is refused", %{dir: dir} do
      tree = Path.join(dir, "data/opt/hermes-0.23.1-7")
      File.mkdir_p!(Path.join(tree, ".venv/bin"))
      File.write!(Path.join(tree, ".venv/bin/hermes"), "")
      File.chmod!(Path.join(tree, ".venv/bin/hermes"), 0o755)
      image(dir)
      gctl(dir, ~w(start kot))

      # The tree must be under /data/opt: the test's own dir fails that, so a
      # well-formed name is checked through its message.
      File.write!(Path.join(dir, "bot-root/kot/hermes-tree"), "/data/opt/hermes-0.23.1-7\n")
      assert {out, 1, _} = gctl(dir, ~w(sandbox-run kot))
      assert out =~ "no hermes in /data/opt/hermes-0.23.1-7"

      File.write!(Path.join(dir, "bot-root/kot/hermes-tree"), "/etc\n")
      assert {out, 1, log} = gctl(dir, ~w(sandbox-run kot))
      assert out =~ "names no hermes tree"
      refute Enum.any?(log, &(&1 =~ " run --bundle"))
    end

    test "a host operation holding the lock: the start fails after the wait", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      File.write!(Path.join(dir, "lock_busy"), "")
      assert {out, 1, log} = gctl(dir, ~w(sandbox-run kot))
      assert out =~ "still works on kot's files"
      refute Enum.any?(log, &(&1 =~ " run --bundle"))
    end

    test "an overlay already mounted there: sandbox-run refuses and never runs runsc", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      mounted_rootfs(dir)
      assert {out, 1, log} = gctl(dir, ~w(sandbox-run kot))
      assert out =~ "already mounted"
      refute Enum.any?(log, &(&1 =~ " run --bundle"))
    end

    test "a native bot has no sandbox-run", %{dir: dir} do
      assert {out, 1, _} = gctl(dir, ~w(sandbox-run kot), env: @native_env)
      assert out =~ "not a gvisor bot"
    end
  end

  describe "sandbox-pre and sandbox-post" do
    test "pre: the old container goes, the netns addresses come back, the stale state goes as the bot", %{dir: dir} do
      image(dir)
      File.touch!(Path.join(dir, "netns/kot"))
      assert {out, 0, log} = gctl(dir, ~w(sandbox-pre kot))
      delete = Enum.find_index(log, &String.ends_with?(&1, "delete --force bot-kot"))
      addr = index_of(log, "ip -n kot addr add 10.78.0.5/32 dev eth0")
      assert delete < addr, out
      assert "ip -n kot route add 10.77.0.1 dev eth0 scope link" in log
      assert "ip -n kot route add default via 10.77.0.1 dev eth0" in log
      refute Enum.any?(log, &(&1 =~ ~r/^ip (netns|link) (add|del)/))

      [req] = for "tenant-fs " <> r <- log, do: Jason.decode!(r)
      [job] = req["jobs"]
      assert job["name"] == "kot"
      assert Enum.map(job["ops"], & &1["path"]) == [["gateway.lock"], ["gateway.pid"], ["gateway_state.json"]]
      assert Enum.all?(job["ops"], &(&1["op"] == "delete"))
      assert File.dir?(Path.join(dir, "sandbox-stage/kot"))
      # Each Exec line has its own mount namespace: sandbox-pre mounts nothing.
      refute Enum.any?(log, &String.starts_with?(&1, "mount "))
    end

    test "pre: the last overlay comes off first; one that will not, refuses the start", %{dir: dir} do
      image(dir)
      File.touch!(Path.join(dir, "netns/kot"))
      d = "#{dir}/run/bot-sandbox/kot"
      File.mkdir_p!("#{d}/rootfs")
      File.mkdir_p!("#{d}/ovl/upper/data/tenants/kot")
      File.write!(Path.join(dir, "mounts"), "#{d}/rootfs\n#{d}/ovl\n")

      assert {_, 0, log} = gctl(dir, ~w(sandbox-pre kot))
      assert index_of(log, "umount #{d}/rootfs") < index_of(log, "umount #{d}/ovl")
      refute File.exists?("#{d}/ovl/upper/data")

      File.rm!(Path.join(dir, "calls"))
      File.mkdir_p!("#{d}/rootfs")
      File.write!(Path.join(dir, "mounts"), "#{d}/rootfs\n")
      File.write!(Path.join(dir, "umount_busy"), "")
      File.write!(Path.join(dir, "umount_stuck"), "")
      assert {out, 1, log} = gctl(dir, ~w(sandbox-pre kot))
      assert out =~ "still has a mount"
      assert out =~ "still mounted"
      refute Enum.any?(log, &String.starts_with?(&1, "mount "))
      assert File.dir?("#{d}/rootfs")
    end

    test "pre: nothing to add when the netns has it all", %{dir: dir} do
      image(dir)
      File.touch!(Path.join(dir, "netns/kot"))
      File.touch!(Path.join(dir, "addr_ok"))
      assert {_, 0, log} = gctl(dir, ~w(sandbox-pre kot))
      refute Enum.any?(log, &String.starts_with?(&1, "ip "))
    end

    test "pre: a stale file tenant-fs could not remove fails the start", %{dir: dir} do
      image(dir)
      File.touch!(Path.join(dir, "netns/kot"))

      File.write!(
        Path.join(dir, "tenant_fs_answer"),
        ~s({"jobs": [{"ok": true, "results": [{"ok": false, "error": "not_regular"}, {"ok": true}, {"ok": true}]}]})
      )

      assert {out, 1, _} = gctl(dir, ~w(sandbox-pre kot))
      assert out =~ "not_regular"
    end

    test "post: the container, the overlay and only this bot's bundle go, the addresses come back", %{dir: dir} do
      File.touch!(Path.join(dir, "netns/kot"))
      d = "#{dir}/run/bot-sandbox/kot"
      File.mkdir_p!("#{d}/rootfs")
      File.mkdir_p!(Path.join(dir, "run/bot-sandbox/kotx"))
      File.write!(Path.join(dir, "mounts"), "#{d}/rootfs\n#{d}/ovl\n#{dir}/run/bot-sandbox/kotx/rootfs\n")
      assert {_, 0, log} = gctl(dir, ~w(sandbox-post kot))
      delete = Enum.find_index(log, &String.ends_with?(&1, "delete --force bot-kot"))
      assert delete < index_of(log, "umount #{d}/rootfs")
      assert File.read!(Path.join(dir, "mounts")) == "#{dir}/run/bot-sandbox/kotx/rootfs\n"
      assert "ip -n kot addr add 10.78.0.5/32 dev eth0" in log
      refute File.exists?(Path.join(dir, "run/bot-sandbox/kot"))
      assert File.exists?(Path.join(dir, "run/bot-sandbox/kotx"))
    end

    test "stop: SIGINT to the running container, never the lock, back once it is gone", %{dir: dir} do
      File.write!(Path.join(dir, "runsc_state"), "running")
      File.touch!(Path.join(dir, "kill_stops"))
      assert {"", 0, log} = gctl(dir, ~w(sandbox-stop kot))
      assert Enum.any?(log, &String.ends_with?(&1, "kill bot-kot INT"))
      refute Enum.any?(log, &String.contains?(&1, "--all"))
      refute Enum.any?(log, &String.starts_with?(&1, "flock"))
    end

    test "stop: waits for MAINPID, not the container", %{dir: dir} do
      File.write!(Path.join(dir, "runsc_state"), "running")
      assert {"", 0, _} = gctl(dir, ~w(sandbox-stop kot), env_vars: [{"MAINPID", "999999999"}])
    end

    test "stop never fails the stop: no container, a refused signal, or a bot that will not exit", %{dir: dir} do
      assert {"", 0, log} = gctl(dir, ~w(sandbox-stop kot))
      refute Enum.any?(log, &String.contains?(&1, " kill "))

      File.write!(Path.join(dir, "runsc_state"), "running")
      File.touch!(Path.join(dir, "kill_fails"))
      assert {out, 0, _} = gctl(dir, ~w(sandbox-stop kot))
      assert out =~ "could not signal kot's sandbox"

      File.rm!(Path.join(dir, "kill_fails"))
      assert {out, 0, _} = gctl(dir, ~w(sandbox-stop kot), wait: 1)
      assert out =~ "still running after 1 s"
    end

    test "post never fails the stop, even without the netns", %{dir: dir} do
      assert {_, 0, _} = gctl(dir, ~w(sandbox-post kot))
    end

    test "post: a busy overlay is detached lazily; one that will not go leaves the dir alone", %{dir: dir} do
      d = "#{dir}/run/bot-sandbox/kot"
      File.mkdir_p!("#{d}/rootfs")
      File.write!(Path.join(dir, "mounts"), "#{d}/rootfs\n")
      File.write!(Path.join(dir, "umount_busy"), "")
      assert {_, 0, log} = gctl(dir, ~w(sandbox-post kot))
      assert "umount -l #{d}/rootfs" in log
      refute File.exists?(d)

      File.mkdir_p!("#{d}/rootfs")
      File.write!(Path.join(dir, "mounts"), "#{d}/rootfs\n")
      File.write!(Path.join(dir, "umount_stuck"), "")
      assert {out, 0, _} = gctl(dir, ~w(sandbox-post kot))
      assert out =~ "still has a mount"
      assert File.dir?("#{d}/rootfs")
    end
  end

  describe "host access" do
    defp running_sandbox(dir) do
      image(dir)
      gctl(dir, ~w(start kot))
      File.mkdir_p!(Path.join(dir, "run/bot-sandbox/kot"))

      File.write!(
        Path.join(dir, "run/bot-sandbox/kot/config.json"),
        Jason.encode!(%{
          "process" => %{"env" => ["A=1", "NOTIFY_SOCKET=/run/systemd/notify", "WATCHDOG_USEC=1", "PATH=/x/.venv/bin:/bin"]}
        })
      )

      File.write!(Path.join(dir, "runsc_state"), "running")
      File.write!(Path.join(dir, "lock_busy"), "")
      File.rm(Path.join(dir, "calls"))
    end

    test "exec while the sandbox runs goes in through runsc exec, as the bot, with the bundle's env", %{dir: dir} do
      running_sandbox(dir)
      assert {out, 0, log} = gctl(dir, ~w(exec kot /bin/true x))
      assert out =~ "ran in the sandbox"
      refute Enum.any?(log, &String.starts_with?(&1, "systemd-run"))
      p = json(Path.join(dir, "exec_process.json"))
      assert p["args"] == ["/bin/true", "x"]
      assert p["env"] == ["A=1", "PATH=/x/.venv/bin:/bin"]
      assert p["user"] == %{"uid" => 990, "gid" => 990, "additionalGids" => []}
      assert p["cwd"] == "#{dir}/tenants/kot/workspace"
      assert p["noNewPrivileges"] == true
      # The process file holds secrets: gone after the job.
      assert File.ls!(Path.join(dir, "run/bot-sandbox/kot")) == ["config.json"]
    end

    test "exec of an asleep gvisor bot takes the lock and runs as before, holding it", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      File.rm(Path.join(dir, "calls"))
      assert {_, 0, log} = gctl(dir, ~w(exec kot /bin/true))
      assert "flock -s -n 8" in log
      assert "systemd-run holds fd 8" in log
      refute Enum.any?(log, &(&1 =~ ~r/runsc .* exec/))
    end

    test "lock held and no sandbox running: exec fails after the wait", %{dir: dir} do
      running_sandbox(dir)
      File.rm!(Path.join(dir, "runsc_state"))
      assert {out, 1, log} = gctl(dir, ~w(exec kot /bin/true), wait: 1)
      assert out =~ "kot is busy"
      refute Enum.any?(log, &String.starts_with?(&1, "systemd-run"))
    end

    # storage-gc: a sandbox whose runsc died (the lock free, the unit down) still
    # has a hermes: its temporary files are not touched.
    test "storage-gc refuses a sandbox still running with the lock free", %{dir: dir} do
      running_sandbox(dir)
      File.rm!(Path.join(dir, "lock_busy"))
      File.rm(Path.join(dir, "active-hermes@kot.service"))
      assert {out, 4, log} = gctl(dir, ~w(storage-gc kot))
      assert out =~ ~s("error": "running")
      refute Enum.any?(log, &String.starts_with?(&1, "systemd-run"))

      # Gone: past the guard (this tree has no storage gc).
      File.rm!(Path.join(dir, "runsc_state"))
      assert {out, 5, _} = gctl(dir, ~w(storage-gc kot))
      assert out =~ "no_storage_gc"
    end

    # Its next start may be its first in a sandbox: the lock is taken, shared.
    test "a native bot's exec holds the lock shared too", %{dir: dir} do
      assert {_, 0, log} = gctl(dir, ~w(exec kot /bin/true), env: ~s(BOT_NET_ADDR="10.78.0.5"\n))
      assert "flock -s -n 8" in log
      assert "systemd-run holds fd 8" in log
    end

    test "procs counts runsc ps without tini while the sandbox runs, the cgroup otherwise", %{dir: dir} do
      running_sandbox(dir)

      File.write!(Path.join(dir, "runsc_ps"), """
      UID       PID       PPID      C         STIME     TIME      CMD
      990       1         0         0         10:00     0s        tini
      990       2         1         3         10:00     12s       hermes
      """)

      assert {"1\n", 0, _} = gctl(dir, ~w(procs kot))

      File.write!(Path.join(dir, "runsc_ps"), File.read!(Path.join(dir, "runsc_ps")) <> "990 9 2 0 10:01 0s bash\n")
      assert {"2\n", 0, _} = gctl(dir, ~w(procs kot))
    end

    test "db-copy without a sandbox: the root helper as the bot into the stage dir, then moved", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      src = Path.join(dir, "tenants/kot/state.db")
      File.write!(src, "x")
      File.mkdir_p!(Path.join(dir, "out"))
      assert {out, 0, log} = gctl(dir, ["db-copy", "kot", src, Path.join(dir, "out/state.db")])
      assert File.read!(Path.join(dir, "out/state.db")) == "SQLite format 3", out
      assert Enum.any?(log, &(&1 =~ ~r"^sqlite-copy 990 990 #{src} #{dir}/sandbox-stage/kot/copy-"))
      assert File.ls!(Path.join(dir, "sandbox-stage/kot")) == []
    end

    test "db-copy while the sandbox runs: the bot-tools helper inside, on the venv's python", %{dir: dir} do
      running_sandbox(dir)
      src = Path.join(dir, "tenants/kot/state.db")
      File.mkdir_p!(Path.join(dir, "out"))
      # The stub's exec only records: what lands in the stage dir is the test's.
      File.mkdir_p!(Path.join(dir, "sandbox-stage/kot"))

      File.write!(src, "x")
      assert {out, 0, _} = gctl(dir, ["db-copy", "kot", src, Path.join(dir, "out/state.db")])
      assert File.read!(Path.join(dir, "out/state.db")) == "SQLite format 3", out
      assert File.ls!(Path.join(dir, "sandbox-stage/kot")) == []
      p = json(Path.join(dir, "exec_process.json"))

      assert [
               "/opt/hermes/.venv/bin/python3",
               "-I",
               "/usr/local/lib/bot-tools/sqlite-copy.py",
               "990",
               "990",
               ^src,
               "/var/backups/self/copy-" <> _
             ] = p["args"]

      refute Enum.any?(File.read!(Path.join(dir, "calls")) |> String.split("\n"), &String.starts_with?(&1, "sqlite-copy"))
    end

    test "db-copy puts a copy only in a backup destination, and never over a dir", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      src = Path.join(dir, "tenants/kot/state.db")
      File.write!(src, "x")
      File.mkdir_p!(Path.join(dir, "out/sub"))
      File.mkdir_p!(Path.join(dir, "etc/ssh"))

      assert {out, 1, _} = gctl(dir, ["db-copy", "kot", src, Path.join(dir, "etc/ssh")])
      assert out =~ "not a backup destination"
      assert File.dir?(Path.join(dir, "etc/ssh"))

      assert {out, 1, _} = gctl(dir, ["db-copy", "kot", src, Path.join(dir, "out/sub")])
      assert out =~ "not a plain file"
      assert File.dir?(Path.join(dir, "out/sub"))

      assert {out, 1, _} = gctl(dir, ["db-copy", "kot", src, Path.join(dir, "out/../etc/x.db")])
      assert out =~ "not a backup destination"
    end

    test "a database gone before its turn: nothing copied, no failure, asleep or awake", %{dir: dir} do
      running_sandbox(dir)
      File.mkdir_p!(Path.join(dir, "out"))
      assert {_, 0, _} = gctl(dir, ["db-copy", "kot", Path.join(dir, "tenants/kot/gone.db"), Path.join(dir, "out/g.db")])
      refute File.exists?(Path.join(dir, "out/g.db"))
      refute File.exists?(Path.join(dir, "exec_process.json"))
    end

    test "the lock held by another host job, then free: the job waits and runs natively", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      File.write!(Path.join(dir, "lock_busy"), "")
      File.write!(Path.join(dir, "lock_frees"), "2")
      File.rm(Path.join(dir, "calls"))
      assert {_, 0, log} = gctl(dir, ~w(exec kot /bin/true), wait: 10)
      assert Enum.count(log, &String.starts_with?(&1, "flock -s -w 1 8")) >= 1
      assert "systemd-run holds fd 8" in log
    end

    test "db-copy takes a copy of its own: a bot holding its file cannot grow root's", %{dir: dir} do
      image(dir)
      gctl(dir, ~w(start kot))
      src = Path.join(dir, "tenants/kot/state.db")
      File.write!(src, "x")
      File.mkdir_p!(Path.join(dir, "out"))
      File.write!(Path.join(dir, "sqlite_copy_mode"), "held")
      dest = Path.join(dir, "out/state.db")
      assert {out, 0, _} = gctl(dir, ["db-copy", "kot", src, dest])
      assert File.read!(dest) == "SQLite format 3", out
      # The bot keeps writing to what it holds: root's copy does not change.
      File.write!(Path.join(dir, "held"), String.duplicate("z", 4096), [:append])
      assert File.read!(dest) == "SQLite format 3"
      refute File.stat!(dest).inode == File.stat!(Path.join(dir, "held")).inode
      assert File.stat!(Path.join(dir, "held")).links == 1
      assert Bitwise.band(File.stat!(dest).mode, 0o777) == 0o600
      assert File.ls!(Path.join(dir, "sandbox-stage/kot")) == []
    end

    for {mode, why} <- [{"link", "cannot open"}, {"fifo", "not a plain file"}, {"sparse", "is sparse"}] do
      test "db-copy refuses a #{mode} left in the stage dir, reads nothing through it", %{dir: dir} do
        image(dir)
        gctl(dir, ~w(start kot))
        src = Path.join(dir, "tenants/kot/state.db")
        File.write!(src, "x")
        File.write!(Path.join(dir, "victim.db"), "everyone's data")
        File.mkdir_p!(Path.join(dir, "out"))
        File.write!(Path.join(dir, "sqlite_copy_mode"), unquote(mode))
        dest = Path.join(dir, "out/state.db")
        task = Task.async(fn -> gctl(dir, ["db-copy", "kot", src, dest]) end)
        assert {out, 1, _} = Task.await(task, 20_000)
        assert out =~ unquote(why)
        refute File.exists?(dest)
        assert File.ls!(Path.join(dir, "out")) == []
        assert File.ls!(Path.join(dir, "sandbox-stage/kot")) == []
      end
    end

    test "db-copy refuses a source outside the bot's dir", %{dir: dir} do
      image(dir)
      File.mkdir_p!(Path.join(dir, "out"))

      for src <- ["/etc/shadow", "#{dir}/tenants/kot/../pes/state.db", "#{dir}/tenants/kotx/state.db"] do
        assert {out, 1, _} = gctl(dir, ["db-copy", "kot", src, Path.join(dir, "out/x.db")])
        assert out =~ "is not below"
      end
    end
  end

  describe "the env file" do
    # zz-gvisor.conf's `+` helpers run as root with this file in their environment.
    test "create refuses a variable that changes how a program starts, and writes nothing", %{dir: dir} do
      for bad <- ~w(BASH_ENV LD_PRELOAD PATH SHELLOPTS PS4 PYTHONSTARTUP GLIBC_TUNABLES ENV IFS) do
        assert {out, 1, _} = gctl(dir, ~w(create kot), stdin: ~s(OPENAI_API_KEY="k"\n#{bad}="/tmp/x"\n))
        assert out =~ "changes how programs start", bad
      end

      assert File.read!(Path.join(dir, "envs/kot.env")) == @gv_env
      assert File.ls!(Path.join(dir, "envs")) == ["kot.env"]
    end

    test "every variable druzhok writes passes" do
      env =
        Druzhok.Runtime.Hermes.base_env(%{tenant_key: "k", timezone: "UTC"})
        |> Map.merge(Druzhok.Runtime.Hermes.env_vars(%{name: "kot", workspace: "/data/tenants/kot/workspace", id: 5}))
        |> Map.merge(%{"BOT_RUNTIME" => "gvisor", "BOT_ROOT" => "20261201", "BOT_NET_ADDR" => "10.78.0.5",
                       "HERMES_ALLOW_WAL_ON_SANDBOX_FS" => "1"})

      [_, pattern] = Regex.run(~r/grep -qE '\^\(([^']*)\)=' "\$tmp"/, File.read!(@ctl))
      re = Regex.compile!("^(" <> pattern <> ")$")
      assert Enum.filter(Map.keys(env), &Regex.match?(re, &1)) == []
      assert Regex.match?(re, "BASH_ENV")
    end

    test "the script pins its own PATH and bash" do
      script = File.read!(@ctl)
      assert script =~ ~r/\A#!\/bin\/bash\n/
      assert script =~ ~r/^export PATH=\/usr\/local\/sbin:\/usr\/local\/bin:\/usr\/sbin:\/usr\/bin:\/sbin:\/bin$/m
    end
  end

  # One list of the shared host files for root.conf, exec and the bundle.
  test "root_props and the bundle take the shared binds from root_mounts" do
    script = File.read!(@ctl)
    [fun] = Regex.run(~r/^root_mounts\(\) \{.*?^\}\n/ms, script)

    {out, 0} =
      System.cmd("bash", ["-c", "ROOT_STATE=/s SOFFICE_SHIM=/shim BOT_TOOLS=/tools name=kot\n" <> fun <> "root_mounts"])

    lines = String.split(out, "\n", trim: true)
    assert length(lines) == 5
    assert script =~ ~r/^root_props\(\) \{.*done < <\(root_mounts\)/ms
    assert script =~ ~r/^sandbox_mounts\(\) \{.*\n  root_mounts\n/ms
  end
end
