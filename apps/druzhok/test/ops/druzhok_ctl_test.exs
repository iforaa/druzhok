defmodule Druzhok.Ops.DruzhokCtlTest do
  @moduledoc """
  Runs the webhook port functions of `ops/druzhok-ctl` in bash with
  `nft`, `systemctl` and `id` stubbed, since the script itself needs root.
  """
  use ExUnit.Case, async: true

  @ctl Path.expand("../../../../ops/druzhok-ctl", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "ctl-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "netns"))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Extract the named functions from the script and call `body` with them.
  defp run(dir, env_file, body) do
    envf = Path.join(dir, "bot.env")
    File.write!(envf, env_file)
    calls = Path.join(dir, "calls")

    functions =
      for f <- ~w(uid_of listener_ports nft_webhook_add nft_webhook_del remove_bind_lock),
          into: "" do
        [fun] = Regex.run(~r/^#{f}\(\) \{.*?^\}\n|^#{f}\(\) +\{[^\n]*\}\n/ms, File.read!(@ctl))
        fun
      end

    script = """
    set -euo pipefail
    NFT_FAMILY=inet NFT_TABLE=druzhok NFT_WEBHOOK_SET=bot_webhook
    UNIT_DIR=#{dir}/units unit=hermes@kot.service user=bot-kot envf=#{envf}
    nft() { echo "nft $*" >> #{calls}; }
    systemctl() { echo "systemctl $*" >> #{calls}; }
    id() { echo 1234; }
    #{functions}
    #{body}
    """

    {out, code} = System.cmd("bash", ["-c", script], stderr_to_stdout: true)
    assert code == 0, out

    %{
      calls: if(File.exists?(calls), do: File.read!(calls), else: ""),
      units: Path.join(dir, "units")
    }
  end

  # The box's systemd ignores SocketBindAllow/Deny (no BPF_FRAMEWORK), so the
  # drop-in an earlier druzhok-ctl wrote is removed rather than kept as a
  # lock that only looks like one.
  test "a leftover bind-lock drop-in is removed, with one daemon-reload", %{dir: dir} do
    dropin = Path.join(dir, "units/hermes@kot.service.d")
    File.mkdir_p!(dropin)
    File.write!(Path.join(dropin, "webhook.conf"), "[Service]\nSocketBindDeny=any\n")

    %{calls: calls} = run(dir, ~s(TELEGRAM_WEBHOOK_PORT="20009"\n), "remove_bind_lock; remove_bind_lock")

    refute File.exists?(dropin)
    assert calls == "systemctl daemon-reload\n"
  end

  test "no drop-in, nothing to do", %{dir: dir} do
    assert %{calls: ""} = run(dir, ~s(OTHER="x"\n), "remove_bind_lock")
  end

  test "the nft element pairs the bot's uid with its port", %{dir: dir} do
    %{calls: calls} =
      run(dir, ~s(TELEGRAM_WEBHOOK_PORT="20009"\n), "nft_webhook_add; nft_webhook_del")

    assert calls ==
             "nft add element inet druzhok bot_webhook { 1234 . 20009 }\n" <>
               "nft delete element inet druzhok bot_webhook { 1234 . 20009 }\n"
  end

  test "live nft adds and removes both ports including slot zero", %{dir: dir} do
    env = ~s(TELEGRAM_WEBHOOK_PORT="20000"\nAPI_SERVER_PORT="21000"\n)
    %{calls: calls} = run(dir, env, "nft_webhook_add; nft_webhook_del")

    expected =
      for op <- ["add", "delete"], port <- [20000, 21000] do
        "nft #{op} element inet druzhok bot_webhook { 1234 . #{port} }"
      end

    assert String.split(calls, "\n", trim: true) == expected
  end

  test "no port, no nft element", %{dir: dir} do
    assert %{calls: ""} = run(dir, ~s(OTHER="x"\n), "nft_webhook_add")
  end

  test "a port line that is not a plain number is ignored", %{dir: dir} do
    assert %{calls: ""} = run(dir, ~s(TELEGRAM_WEBHOOK_PORT="20009; reboot"\n), "nft_webhook_add")
  end

  # The members file /etc/nftables.conf includes after druzhok.nft, so a reload
  # (`flush ruleset`) brings the sets back with their bots instead of empty.
  defp persist(dir, passwd, envs) do
    envdir = Path.join(dir, "envs")
    File.mkdir_p!(envdir)
    for {name, body} <- envs, do: File.write!(Path.join(envdir, "#{name}.env"), body)
    members = Path.join(dir, "nftables.d/druzhok.zz-members.nft")
    fun =
      for f <- ~w(listener_ports nft_persist members_lock nft_persist_locked), into: "" do
        [body] = Regex.run(~r/^#{f}\(\) \{.*?^\}\n/ms, File.read!(@ctl))
        body
      end

    script = """
    set -euo pipefail
    NFT_FAMILY=inet NFT_TABLE=druzhok NFT_SET=bot_uids NFT_WEBHOOK_SET=bot_webhook
    ENVDIR=#{envdir} NFT_MEMBERS=#{members}
    getent() { printf '%s' '#{passwd}'; }
    #{fun}
    nft_persist
    """

    {out, code} = System.cmd("bash", ["-c", script], stderr_to_stdout: true)
    assert code == 0, out
    {File.read!(members), File.ls!(Path.dirname(members))}
  end

  test "the saved members are every bot uid and every bot's webhook port", %{dir: dir} do
    passwd =
      "root:x:0:0::/root:/bin/bash\n" <>
        "bot-kot:x:990:990::/data/tenants/kot:/usr/sbin/nologin\n" <>
        "caddy:x:999:988::/var/lib/caddy:/usr/sbin/nologin\n" <>
        "bot-pes:x:991:991::/data/tenants/pes:/usr/sbin/nologin\n"

    {text, files} =
      persist(dir, passwd, [{"kot", ~s(TELEGRAM_WEBHOOK_PORT="20009"\n)}, {"pes", ~s(OTHER="x"\n)}])

    lines = text |> String.split("\n", trim: true) |> Enum.reject(&String.starts_with?(&1, "#"))

    assert lines == [
             "add element inet druzhok bot_uids { 990,991 }",
             "add element inet druzhok bot_webhook { 990 . 20009 }"
           ]

    # The temporary dot file is gone: the include glob never sees a half-written one.
    assert Enum.reject(files, &(&1 == ".druzhok-members.lock")) == ["druzhok.zz-members.nft"]
  end

  test "saved pairs retain distinct large uids sharing the same netns port numbers", %{dir: dir} do
    passwd = "bot-a:x:300000:300000::/x:/y\nbot-b:x:499999:499999::/x:/y\n"
    env = ~s(TELEGRAM_WEBHOOK_PORT="20009"\nAPI_SERVER_PORT="21009"\n)
    {text, _} = persist(dir, passwd, [{"a", env}, {"b", env}])

    assert text =~ "bot_webhook { 300000 . 20009,300000 . 21009,499999 . 20009,499999 . 21009 }"
  end

  test "no bots: no add element lines, which nft would refuse empty", %{dir: dir} do
    {text, _} = persist(dir, "root:x:0:0::/root:/bin/bash\n", [])
    refute text =~ "add element"
  end

  test "a port line that is not a plain number is not saved", %{dir: dir} do
    {text, _} =
      persist(dir, "bot-kot:x:990:990::/x:/y\n", [{"kot", ~s(TELEGRAM_WEBHOOK_PORT="20009; reboot"\n)}])

    refute text =~ "bot_webhook"
  end

  # nft's include glob loads files in sorted order: the sets must be declared
  # (bootstrap installs them as druzhok.nft) before the members file adds to them.
  test "the members file sorts after the file that declares the sets" do
    bootstrap = File.read!(Path.expand("../../../../ops/bootstrap.sh", __DIR__))
    [_, decl] = Regex.run(~r{install -m 0644 "\$OPS/nftables-druzhok\.nft" /etc/nftables\.d/(\S+)}, bootstrap)
    [_, members] = Regex.run(~r{^NFT_MEMBERS=/etc/nftables\.d/(\S+)$}m, File.read!(@ctl))

    assert decl < members, "#{members} would load before #{decl} declares the sets"
  end

  test "a bot user without an env file is saved without a port, and nothing fails", %{dir: dir} do
    {text, _} = persist(dir, "bot-kot:x:990:990::/x:/y\nbot-gone:x:991:991::/x:/y\n", [{"kot", ~s(TELEGRAM_WEBHOOK_PORT="20009"\n)}])

    assert text =~ "add element inet druzhok bot_uids { 990,991 }"
    assert text =~ "add element inet druzhok bot_webhook { 990 . 20009 }"
  end

  # systemctl show answers per property; everything else is the same stub.
  defp status_of(dir, active, sub, procs \\ nil) do
    cg = Path.join(dir, "cg")
    File.mkdir_p!(cg)
    if procs, do: File.write!(Path.join(cg, "cgroup.procs"), Enum.map_join(1..procs, "", &"#{&1}\n"))

    functions =
      for f <- ~w(unit_status unit_procs), into: "" do
        [fun] = Regex.run(~r/^#{f}\(\) \{.*?^\}\n/ms, File.read!(@ctl))
        fun
      end

    script = """
    set -euo pipefail
    unit=hermes@kot.service CGROUP_ROOT=""
    systemctl() {
      case "$3" in
        ActiveState) echo #{active};;
        SubState) echo #{sub};;
        ControlGroup) echo #{cg};;
      esac
    }
    #{functions}
    echo "$(unit_status) $(unit_procs)"
    """

    {out, 0} = System.cmd("bash", ["-c", script], stderr_to_stdout: true)
    String.trim(out)
  end

  test "status tells systemd's restart loop and a drain from a start and a stop", %{dir: dir} do
    assert status_of(dir, "activating", "start") =~ ~r/^activating /
    assert status_of(dir, "activating", "auto-restart") =~ ~r/^restarting /
    assert status_of(dir, "deactivating", "stop-sigterm") =~ ~r/^stopping /
    assert status_of(dir, "active", "running") =~ ~r/^active /
    assert status_of(dir, "reloading", "x") =~ ~r/^inactive /
  end

  test "procs counts the unit's cgroup, 0 without one", %{dir: dir} do
    assert status_of(dir, "active", "running", 1) == "active 1"
    assert status_of(dir, "active", "running", 3) == "active 3"
    assert status_of(dir <> "-none", "inactive", "dead") == "inactive 0"
  end

  # The bot owns its tenant dir, so `home` or `workspace` may be a symlink it
  # planted. `install -d` there would chown and chmod the link's target as root.
  defp tenant_dirs(root) do
    [fun] = Regex.run(~r/^tenant_dirs\(\) \{.*?^\}\n/ms, File.read!(@ctl))

    script = """
    set -euo pipefail
    die() { echo "druzhok-ctl: $*" >&2; exit 1; }
    root=#{root}
    #{fun}
    tenant_dirs
    """

    System.cmd("bash", ["-c", script], stderr_to_stdout: true)
  end

  test "create makes missing home and workspace and keeps existing ones", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "workspace"))
    File.write!(Path.join(dir, "workspace/keep"), "x")

    assert {_, 0} = tenant_dirs(dir)
    assert File.dir?(Path.join(dir, "home"))
    assert File.read!(Path.join(dir, "workspace/keep")) == "x"
  end

  test "create refuses a home or workspace that is a symlink, and leaves the target alone", %{dir: dir} do
    target = Path.join(dir, "elsewhere")
    File.mkdir_p!(target)
    File.chmod!(target, 0o755)

    for d <- ~w(home workspace) do
      root = Path.join(dir, "tenant-#{d}")
      File.mkdir_p!(root)
      File.ln_s!(target, Path.join(root, d))

      assert {out, 1} = tenant_dirs(root)
      assert out =~ "#{d} is a symlink"
    end

    assert File.stat!(target).mode |> Bitwise.band(0o777) == 0o755
    assert File.ls!(target) == []
  end

  test "the script never runs install -d below the tenant dir" do
    refute File.read!(@ctl) =~ ~r/install -d[^\n]*\$root\//
  end

  # /etc/druzhok/druzhok.env is the service's own env file, sourced by root.
  test "the name druzhok is refused before anything is written" do
    script = File.read!(@ctl) |> String.replace(~S<[ "$(id -u)" -eq 0 ] || die "must run as root">, "")
    {out, code} = System.cmd("bash", ["-c", script, "druzhok-ctl", "create", "druzhok"], stderr_to_stdout: true)
    assert code == 1
    assert out =~ "reserved bot name"
  end

  # The druzhok user may run `create` with any name, so a name whose env file is
  # some other root file (the old backup keys, sourced by root) must not let it
  # be overwritten: that was druzhok -> root.
  describe "create with no bot user" do
    test "refuses to overwrite an env file that is not a bot's, and leaves it as it was", %{dir: dir} do
      envdir = Path.join(dir, "etc")
      File.mkdir_p!(envdir)
      keys = Path.join(envdir, "backup-s3.env")
      File.write!(keys, "AWS_ACCESS_KEY_ID=a\nAWS_SECRET_ACCESS_KEY=b\n")

      {out, code} =
        ctl(Path.join(dir, "tenants"), false, ["create", "backup-s3"], envdir: envdir, stdin: ~S<A="$(id)">)

      assert code == 1
      assert out =~ "refusing to overwrite"
      assert File.read!(keys) == "AWS_ACCESS_KEY_ID=a\nAWS_SECRET_ACCESS_KEY=b\n"
    end

    test "refuses a dangling symlink in its place", %{dir: dir} do
      envdir = Path.join(dir, "etc")
      File.mkdir_p!(envdir)
      File.ln_s!(Path.join(dir, "nowhere"), Path.join(envdir, "kot.env"))

      assert {out, 1} = ctl(Path.join(dir, "tenants"), false, ["create", "kot"], envdir: envdir)
      assert out =~ "refusing to overwrite"
      refute File.exists?(Path.join(dir, "nowhere"))
    end
  end

  # create and destroy touch a user-less name's env file only when it is a bot's.
  test "bot_envf: only a regular file with the bot's token line", %{dir: dir} do
    [fun] = Regex.run(~r/^bot_envf\(\) \{[^\n]*\}\n/m, File.read!(@ctl))
    envf = Path.join(dir, "x.env")

    check = fn ->
      {_, code} = System.cmd("bash", ["-c", "envf=#{envf}\n#{fun}bot_envf"], stderr_to_stdout: true)
      code == 0
    end

    refute check.()
    File.write!(envf, ~s<TELEGRAM_BOT_TOKEN="1:x"\nTZ="UTC"\n>)
    assert check.()
    File.write!(envf, "AWS_ACCESS_KEY_ID=a\n")
    refute check.()
    File.write!(Path.join(dir, "real.env"), ~s<TELEGRAM_BOT_TOKEN="1:x"\n>)
    File.rm!(envf)
    File.ln_s!(Path.join(dir, "real.env"), envf)
    refute check.()
  end

  # The script with its root check off, /data/tenants moved to `tenants` and
  # `id` answering for a bot user that is there (`exists`) or not.
  defp ctl(tenants, exists, args, opts \\ []) do
    script =
      File.read!(@ctl)
      # the PATH a root run pins; the stubs here are found on the test PATH
      |> String.replace(~r/^export PATH=.*$/m, "")
      |> String.replace(~S<[ "$(id -u)" -eq 0 ] || die "must run as root">, "")
      |> String.replace("TENANTS=/data/tenants", "TENANTS=#{tenants}")
      |> then(fn s ->
        if d = opts[:envdir], do: String.replace(s, "ENVDIR=/etc/druzhok", "ENVDIR=#{d}"), else: s
      end)

    script =
      case opts[:stdin] do
        nil -> script
        input -> "exec <<'STDIN'\n#{input}\nSTDIN\n" <> script
      end

    script = "id() { #{if exists, do: "echo 1234", else: "return 1"}; }\n" <> script
    System.cmd("bash", ["-c", script, "druzhok-ctl" | args], stderr_to_stdout: true)
  end

  describe "purge" do
    test "removes a destroyed bot's dir, and a link in it without its target", %{dir: dir} do
      outside = Path.join(dir, "outside")
      File.mkdir_p!(Path.join(dir, "tenants/kot/workspace"))
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "keep"), "x")
      File.ln_s!(outside, Path.join(dir, "tenants/kot/workspace/link"))

      assert {_, 0} = ctl(Path.join(dir, "tenants"), false, ["purge", "kot"])
      refute File.exists?(Path.join(dir, "tenants/kot"))
      assert File.read!(Path.join(outside, "keep")) == "x"
      # Nothing there is fine too.
      assert {_, 0} = ctl(Path.join(dir, "tenants"), false, ["purge", "kot"])
    end

    test "refuses while the bot's user exists, a tenant dir that is a link, and a bad name", %{dir: dir} do
      tenants = Path.join(dir, "tenants")
      File.mkdir_p!(Path.join(tenants, "kot"))
      assert {out, 1} = ctl(tenants, true, ["purge", "kot"])
      assert out =~ "bot still exists"
      assert File.dir?(Path.join(tenants, "kot"))

      outside = Path.join(dir, "outside")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "keep"), "x")
      File.ln_s!(outside, Path.join(tenants, "lnk"))
      assert {out, 1} = ctl(tenants, false, ["purge", "lnk"])
      assert out =~ "symlink"
      assert File.read!(Path.join(outside, "keep")) == "x"

      assert {out, 1} = ctl(tenants, false, ["purge", "../outside"])
      assert out =~ "invalid bot name"
      assert File.exists?(Path.join(outside, "keep"))
    end
  end

  # Disk limits (disk limit spec, "ops/druzhok-ctl"): the whole script with its
  # root check off and every quota tool stubbed. `quota_tools: false` leaves
  # setquota and repquota out, as on a box without the package.
  @csv """
  User,BlockStatus,FileStatus,BlockUsed,BlockSoftLimit,BlockHardLimit,BlockGrace,FileUsed,FileSoftLimit,FileHardLimit,FileGrace
  #0,ok,ok,123456,0,0,,5000,0,0,
  #990,ok,ok,2048,0,1048576,,31,0,100000,
  #991,"+-",ok,1048576,0,1048576,,10,0,100000,
  """

  @passwd "root:x:0:0::/root:/bin/bash\n" <>
            "bot-kot:x:990:990::/data/tenants/kot:/usr/sbin/nologin\n" <>
            "caddy:x:999:988::/var/lib/caddy:/usr/sbin/nologin\n" <>
            "bot-pes:x:991:991::/data/tenants/pes:/usr/sbin/nologin\n" <>
            "bot-new:x:992:992::/data/tenants/new:/usr/sbin/nologin\n"

  defp quota_ctl(dir, args, opts \\ []) do
    calls = Path.join(dir, "calls")
    File.mkdir_p!(Path.join(dir, "envs"))
    File.write!(Path.join(dir, "envs/kot.env"), ~s(TELEGRAM_WEBHOOK_PORT="20009"\n))

    script =
      File.read!(@ctl)
      # the PATH a root run pins; the stubs here are found on the test PATH
      |> String.replace(~r/^export PATH=.*$/m, "")
      |> String.replace(~S<[ "$(id -u)" -eq 0 ] || die "must run as root">, "")
      |> String.replace("TENANTS=/data/tenants", "TENANTS=#{dir}/tenants")
      |> String.replace("ENVDIR=/etc/druzhok", "ENVDIR=#{dir}/envs")
      |> String.replace("UNIT_DIR=/etc/systemd/system", "UNIT_DIR=#{dir}/units")
      |> String.replace(
        "NFT_MEMBERS=/etc/nftables.d/druzhok.zz-members.nft",
        "NFT_MEMBERS=#{dir}/nft/druzhok.zz-members.nft"
      )

    tools =
      if Keyword.get(opts, :quota_tools, true) do
        """
        setquota() { echo "setquota $*" >> #{calls}; return #{Keyword.get(opts, :setquota_exit, 0)}; }
        repquota() { echo "repquota $*" >> #{calls}; printf '%s' '#{Keyword.get(opts, :csv, @csv)}'; }
        """
      else
        ""
      end

    stubs = """
    id() { #{if Keyword.get(opts, :exists, true), do: "echo 990", else: "return 1"}; }
    findmnt() { echo "/dev/vdb /data #{Keyword.get(opts, :mount_opts, "rw,relatime,quota,usrquota")}"; }
    tune2fs() { printf 'Filesystem volume name:   druzhok-data\nFilesystem features:      #{Keyword.get(opts, :features, "has_journal ext_attr quota extent")}\n'; }
    getent() { printf '%s' '#{@passwd}'; }
    systemctl() { echo "systemctl $*" >> #{calls}; }
    nft() { :; }
    pkill() { :; }
    pgrep() { return 1; }
    userdel() { echo "userdel $*" >> #{calls}; }
    #{tools}
    """

    {out, code} =
      System.cmd("bash", ["-c", stubs <> script, "druzhok-ctl" | args],
        stderr_to_stdout: true,
        env: [{"PATH", path(dir, Keyword.get(opts, :quota_tools, true))}]
      )

    {out, code, if(File.exists?(calls), do: File.read!(calls), else: "")}
  end

  # Without the tools: a PATH of only what the script runs besides them, since
  # a dev machine may have a setquota of its own (macOS does).
  defp path(_dir, true), do: System.get_env("PATH")

  defp path(dir, false) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for tool <- ~w(awk tr sed grep cat mktemp mkdir dirname mv chmod rm rmdir sleep head flock),
        exe = System.find_executable(tool),
        not File.exists?(Path.join(bin, tool)),
        do: File.ln_s!(exe, Path.join(bin, tool))

    bin
  end

  describe "quota" do
    test "bad arguments fail, with quotas on or off", %{dir: dir} do
      for args <- [["kot"], ["kot", "0", "5"], ["kot", "abc", "5"], ["kot", "10"], ["kot", "off", "x"], ["kot", "10", "-1"]],
          tools <- [true, false] do
        assert {out, 1, ""} = quota_ctl(dir, ["quota" | args], quota_tools: tools)
        assert out =~ "usage: druzhok-ctl quota", inspect(args)
      end
    end

    test "sets hard limits only, in KB and files, on the tenants' mount", %{dir: dir} do
      assert {_, 0, calls} = quota_ctl(dir, ~w(quota kot 1024 100000))
      assert calls == "setquota -u bot-kot 0 1048576 0 100000 /data\n"
    end

    test "off clears both limits", %{dir: dir} do
      assert {_, 0, "setquota -u bot-kot 0 0 0 0 /data\n"} = quota_ctl(dir, ~w(quota kot off))
    end

    test "a setquota failure is an error", %{dir: dir} do
      assert {out, 1, _} = quota_ctl(dir, ~w(quota kot 1024 100000), setquota_exit: 1)
      assert out =~ "setquota failed for bot-kot"
    end

    # A bot that never started has no user; its first start sets the limit.
    test "a missing user: setting exits 3, clearing has nothing to do", %{dir: dir} do
      assert {out, 3, ""} = quota_ctl(dir, ~w(quota kot 1024 100000), exists: false)
      assert out =~ "no user for bot kot yet"
      assert {_, 0, ""} = quota_ctl(dir, ~w(quota kot off), exists: false)
    end
  end

  describe "quotas off" do
    # Each of the three conditions alone turns them off: the tools, the mount
    # option, the ext4 feature.
    @off [
      [quota_tools: false],
      [mount_opts: "rw,relatime"],
      [mount_opts: "rw,relatime,grpquota"],
      [features: "has_journal ext_attr extent"],
      [features: "has_journal project extent"]
    ]

    test "quota does nothing and succeeds; disk and disk-all print -; quotas says off", %{dir: dir} do
      assert {"on\n", 0, ""} = quota_ctl(dir, ~w(quotas))

      for opts <- @off do
        assert {"off\n", 0, ""} = quota_ctl(dir, ~w(quotas), opts), inspect(opts)
        assert {"", 0, ""} = quota_ctl(dir, ~w(quota kot 1024 100000), opts), inspect(opts)
        assert {"-\n", 0, ""} = quota_ctl(dir, ~w(disk kot), opts), inspect(opts)
        assert {"-\n", 0, ""} = quota_ctl(dir, ~w(disk-all), opts), inspect(opts)
      end
    end
  end

  describe "disk" do
    test "one bot's figures from repquota, by uid", %{dir: dir} do
      assert {"2048|1048576|31|100000\n", 0, calls} = quota_ctl(dir, ~w(disk kot))
      assert calls == "repquota -u -n -O csv /data\n"
    end

    test "a user repquota does not list uses nothing and has no limit", %{dir: dir} do
      assert {"0|0|0|0\n", 0, _} = quota_ctl(dir, ~w(disk kot), csv: "User,BlockStatus\n")
    end

    test "disk-all: every bot user from one repquota, no name needed", %{dir: dir} do
      assert {out, 0, calls} = quota_ctl(dir, ~w(disk-all))

      assert out ==
               "kot|2048|1048576|31|100000\n" <>
                 "pes|1048576|1048576|10|100000\n" <>
                 "new|0|0|0|0\n"

      assert calls == "repquota -u -n -O csv /data\n"
    end

    test "other commands still need a valid name", %{dir: dir} do
      assert {out, 1, _} = quota_ctl(dir, ["disk", "../x"])
      assert out =~ "invalid bot name"
    end
  end

  # Linux reuses uids: a new bot must not inherit a destroyed one's limits.
  test "destroy clears the user's limits before userdel", %{dir: dir} do
    assert {_, 0, calls} = quota_ctl(dir, ~w(destroy kot))
    lines = String.split(calls, "\n", trim: true)
    clear = Enum.find_index(lines, &(&1 == "setquota -u bot-kot 0 0 0 0 /data"))
    del = Enum.find_index(lines, &(&1 == "userdel bot-kot"))
    assert clear && del && clear < del
  end

  test "destroy with quotas off goes on without setquota", %{dir: dir} do
    assert {_, 0, calls} = quota_ctl(dir, ~w(destroy kot), quota_tools: false)
    refute calls =~ "setquota"
    assert calls =~ "userdel bot-kot"
  end

  # A private network for each bot (gVisor phase 1): the whole script with its
  # root check off, every path below `dir`, and the network tools stubbed, each
  # call logged to `calls`. Files in `dir` steer the stubs: `active-<unit>`
  # (systemctl is-active), `match` (the netns queries answer as netns-up left
  # them), `pids` (ip netns pids), `netns_list`, `ip_fail` (one ip subcommand
  # that fails), `apply_fail`.
  defp net_ctl(dir, args, opts \\ []) do
    calls = Path.join(dir, "calls")
    bin = Path.join(dir, "bin")
    for d <- ~w(envs units nft netns bin), do: File.mkdir_p!(Path.join(dir, d))
    File.write!(Path.join(dir, "envs/kot.env"), Keyword.get(opts, :env, ~s(TELEGRAM_WEBHOOK_PORT="20005"\nBOT_NET_ADDR="10.78.0.5"\n)))
    File.write!(Path.join(dir, "nft/druzhok.nft"), "table inet druzhok {}\ndelete table inet druzhok\ntable inet druzhok { rules }\n")
    File.write!(Path.join(dir, "nft/druzhok.nft.new"), "table inet druzhok {}\ndelete table inet druzhok\ntable inet druzhok { new rules }\n")

    # exec runs systemd-run with `exec`, which needs a file, not a function.
    for {tool, body} <- [
          {"systemd-run", ~s(echo "systemd-run $*" >> #{calls}; printf '%s\\n' "$@" > #{dir}/run_args)},
          {"nft-apply-confirm", """
          echo "nft-apply-confirm $*" >> #{calls}
          [ "$1" != apply ] || cp "$2" #{dir}/loaded
          [ ! -f #{dir}/apply_fail ]
          """}
        ] do
      File.write!(Path.join(bin, tool), "#!/usr/bin/env bash\n" <> body <> "\n")
      File.chmod!(Path.join(bin, tool), 0o755)
    end

    script =
      File.read!(@ctl)
      # the PATH a root run pins; the stubs here are found on the test PATH
      |> String.replace(~r/^export PATH=.*$/m, "")
      |> String.replace(~S<[ "$(id -u)" -eq 0 ] || die "must run as root">, "")
      |> String.replace("TENANTS=/data/tenants", "TENANTS=#{dir}/tenants")
      |> String.replace("ENVDIR=/etc/druzhok", "ENVDIR=#{dir}/envs")
      |> String.replace("UNIT_DIR=/etc/systemd/system", "UNIT_DIR=#{dir}/units")
      |> String.replace("NFT_MEMBERS=/etc/nftables.d/druzhok.zz-members.nft", "NFT_MEMBERS=#{dir}/nft/druzhok.zz-members.nft")
      |> String.replace("NFT_RULES=/etc/nftables.d/druzhok.nft", "NFT_RULES=#{dir}/nft/druzhok.nft")
      |> String.replace("NFT_STAGED=/etc/nftables.d/druzhok.nft.new", "NFT_STAGED=#{dir}/nft/druzhok.nft.new")
      |> String.replace("NFT_APPLY_CONFIRM=/usr/local/sbin/nft-apply-confirm", "NFT_APPLY_CONFIRM=#{bin}/nft-apply-confirm")
      |> String.replace("NETNS_DIR=/run/netns", "NETNS_DIR=#{dir}/netns")
      |> String.replace("ROOTS_DIR=/data/opt", "ROOTS_DIR=#{dir}/opt")
      |> String.replace("ROOT_STATE=/var/lib/bot-root", "ROOT_STATE=#{dir}/bot-root")
      |> String.replace("SANDBOX_DIR=/run/bot-sandbox", "SANDBOX_DIR=#{dir}/run/bot-sandbox")
      |> String.replace("SANDBOX_STAGE=/data/sandbox-stage", "SANDBOX_STAGE=#{dir}/sandbox-stage")
      |> String.replace("    echo /opt/hermes\n", "    echo #{dir}/opt/hermes\n")

    uids = Keyword.get(opts, :live_uids, "990, 991, 992")
    pairs = Keyword.get(opts, :live_pairs, "990 . 20005")

    stubs = """
    id() { echo 990; }
    getent() { printf '%s' '#{@passwd}'; }
    chown() { :; }
    useradd() { :; }
    install() { mkdir -p "${@: -1}"; }
    pkill() { echo "pkill $*" >> #{calls}; }
    pgrep() { return 1; }
    flock() { echo "flock $*" >> #{calls}; [ ! -f "#{dir}/flock-busy" ]; }
    userdel() { echo "userdel $*" >> #{calls}; }
    sysctl() { echo "sysctl $*" >> #{calls}; }
    systemctl() {
      echo "systemctl $*" >> #{calls}
      if [ "$1" = is-active ]; then [ -f "#{dir}/active-$3" ]; return; fi
      if [ "$1" = show ] && [ "$2" = -p ] && [ "$3" = ActiveState ]; then
        if [ -f "#{dir}/state-$5" ]; then cat "#{dir}/state-$5"; elif [ -f "#{dir}/active-$5" ]; then echo active; else echo inactive; fi
      fi
    }
    nft() {
      echo "nft $*" >> #{calls}
      case "$1" in
        -f) cat "$2" > #{dir}/loaded ;;
        list)
          echo "table inet druzhok {"; echo "  set $5 {"
          case "$5" in
            bot_uids) [ -z "#{uids}" ] || printf '    elements = { %s }\\n' "#{uids}" ;;
            bot_webhook) [ -z "#{pairs}" ] || printf '    elements = { %s }\\n' "#{pairs}" ;;
          esac
          echo "  }"; echo "}" ;;
      esac
    }
    ip() {
      local q="$*"
      case "$q" in
        "netns pids kot") cat #{dir}/pids 2>/dev/null; return 0 ;;
        "netns list") cat #{dir}/netns_list 2>/dev/null; return 0 ;;
        "-n other -4 -o addr show") echo "2: eth0    inet 10.78.0.5/32 scope global eth0"; return 0 ;;
      esac
      if [ -f #{dir}/match ]; then
        case "$q" in
          "-n kot -4 -o addr show dev eth0") echo "2: eth0    inet 10.78.0.5/32 scope global eth0"; return 0 ;;
          "-n kot route show") printf '10.77.0.1 dev eth0 scope link \\ndefault via 10.77.0.1 dev eth0 \\n'; return 0 ;;
          "-n kot route show default") echo "default via 10.77.0.1 dev eth0 "; return 0 ;;
          "-n kot -o link show lo") echo "1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536"; return 0 ;;
          "netns exec kot sysctl -n net.ipv6.conf.all.disable_ipv6") echo 1; return 0 ;;
          "-o link show dev vb5 up") echo "7: vb5@if2: <BROADCAST,UP,LOWER_UP> mtu 1500"; return 0 ;;
          "-4 -o addr show dev vb5") echo "7: vb5    inet 10.77.0.1/32 scope link vb5"; return 0 ;;
          "route show 10.78.0.5/32") echo "10.78.0.5 dev vb5 scope link src 10.77.0.1 "; return 0 ;;
        esac
      fi
      case "$q" in
        *" show"*|*" show "*) return 1 ;;
      esac
      echo "ip $q" >> #{calls}
      if [ -f #{dir}/ip_fail ] && [ "$q" = "$(cat #{dir}/ip_fail)" ]; then return 1; fi
      return 0
    }
    """

    stdin = Path.join(dir, "stdin")
    File.write!(stdin, Keyword.get(opts, :stdin, ""))

    {out, code} =
      System.cmd("bash", ["-c", stubs <> "{\n" <> script <> "\n} < " <> stdin, "druzhok-ctl" | args],
        stderr_to_stdout: true,
        env: [{"PATH", "#{bin}:#{System.get_env("PATH")}"}]
      )

    log = if File.exists?(calls), do: File.read!(calls) |> String.split("\n", trim: true), else: []
    {out, code, log}
  end

  defp index_of(log, line), do: Enum.find_index(log, &(&1 == line))

  describe "nft-reload" do
    test "loads the table and every bot's members as one file in one nft -f", %{dir: dir} do
      assert {out, 0, log} = net_ctl(dir, ~w(nft-reload))
      assert out =~ "3 bot uid(s), 1 listener pair(s)"
      assert [_] = Enum.filter(log, &String.starts_with?(&1, "nft -f "))
      refute Enum.any?(log, &(&1 =~ ~r/^nft (add|delete) /))

      loaded = File.read!(Path.join(dir, "loaded"))
      assert loaded =~ "table inet druzhok { rules }"
      assert loaded =~ "add element inet druzhok bot_uids { 990,991,992 }"
      assert loaded =~ "add element inet druzhok bot_webhook { 990 . 20005 }"
      # The table first, then what goes in its sets.
      assert :binary.match(loaded, "{ rules }") < :binary.match(loaded, "add element")
      # The combined file is gone, the saved members stay for the include.
      assert File.ls!(Path.join(dir, "nft")) |> Enum.reject(&String.starts_with?(&1, ".druzhok-members")) |> Enum.sort() ==
               ["druzhok.nft", "druzhok.nft.new", "druzhok.zz-members.nft"]
    end

    test "fails loudly when the live sets come out short", %{dir: dir} do
      assert {out, 1, _} = net_ctl(dir, ~w(nft-reload), live_uids: "990, 991")
      assert out =~ "bot_uids holds 2 uid(s) for 3 bot user(s)"
      assert {out, 1, _} = net_ctl(dir, ~w(nft-reload), live_uids: "")
      assert out =~ "check egress now"
      assert {_, 1, _} = net_ctl(dir, ~w(nft-reload), live_pairs: "")
    end

    test "with the timer: the staged rules and the members go to nft-apply-confirm", %{dir: dir} do
      assert {_, 0, log} = net_ctl(dir, ~w(nft-reload --confirm-timer))
      assert [apply] = Enum.filter(log, &String.starts_with?(&1, "nft-apply-confirm "))

      assert apply =~
               ~r{^nft-apply-confirm apply \S+/\.druzhok-reload\.\w+ #{dir}/nft/druzhok\.nft --save #{dir}/nft/druzhok\.nft\.new --members /usr/local/sbin/druzhok-ctl nft-members$}

      loaded = File.read!(Path.join(dir, "loaded"))
      assert loaded =~ "{ new rules }"
      assert loaded =~ "add element inet druzhok bot_uids { 990,991,992 }"
      refute Enum.any?(log, &String.starts_with?(&1, "nft -f"))
    end

    test "with the timer, short sets roll back at once", %{dir: dir} do
      assert {_, 1, log} = net_ctl(dir, ~w(nft-reload --confirm-timer), live_uids: "990")
      assert "nft-apply-confirm rollback inet druzhok" in log
    end

    test "a failed load is an error; anything but --confirm-timer is refused", %{dir: dir} do
      File.write!(Path.join(dir, "apply_fail"), "")
      assert {out, 1, _} = net_ctl(dir, ~w(nft-reload --confirm-timer))
      assert out =~ "did not load"
      assert {out, 1, _} = net_ctl(dir, ~w(nft-reload /tmp/evil.nft))
      assert out =~ "usage: druzhok-ctl nft-reload"
      assert {_, 1, _} = net_ctl(dir, ~w(nft-reload --confirm-timer x))
    end

    test "nft-members saves the members and prints them", %{dir: dir} do
      assert {out, 0, _} = net_ctl(dir, ~w(nft-members))
      assert out =~ "add element inet druzhok bot_uids { 990,991,992 }"
    end
  end

  describe "netns-up" do
    @contract [
      "ip netns add kot",
      "ip netns exec kot sysctl -q -w net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1",
      "ip link add vb5 type veth peer name eth0 netns kot",
      "ip link set vb5 up",
      "ip addr add 10.77.0.1/32 dev vb5 scope link",
      "ip -n kot link set lo up",
      "ip -n kot addr add 10.78.0.5/32 dev eth0",
      "ip -n kot link set eth0 up",
      "ip -n kot route add 10.77.0.1 dev eth0 scope link",
      "ip -n kot route add default via 10.77.0.1 dev eth0",
      "ip route replace 10.78.0.5/32 dev vb5 src 10.77.0.1"
    ]

    test "builds the netns, the veth, the addresses and the routes of the contract", %{dir: dir} do
      assert {_, 0, log} = net_ctl(dir, ~w(netns-up kot))
      assert Enum.filter(log, &String.starts_with?(&1, "ip ")) == @contract
      assert "sysctl -q -w net.ipv6.conf.vb5.disable_ipv6=1" in log
    end

    test "the address follows the id: 10.78.<id div 256>.<id rem 256>, veth vb<id>", %{dir: dir} do
      assert {_, 0, log} = net_ctl(dir, ~w(netns-up kot), env: ~s(BOT_NET_ADDR="10.78.1.44"\n))
      assert "ip link add vb300 type veth peer name eth0 netns kot" in log
      assert "ip route replace 10.78.1.44/32 dev vb300 src 10.77.0.1" in log
    end

    test "a netns that already matches is left alone", %{dir: dir} do
      File.write!(Path.join(dir, "netns/kot"), "")
      File.write!(Path.join(dir, "match"), "")
      assert {_, 0, log} = net_ctl(dir, ~w(netns-up kot))
      assert Enum.filter(log, &String.starts_with?(&1, "ip ")) == []
    end

    test "a netns that does not match is rebuilt, but never with processes in it", %{dir: dir} do
      File.write!(Path.join(dir, "netns/kot"), "")
      assert {_, 0, log} = net_ctl(dir, ~w(netns-up kot))
      assert ["ip netns delete kot" | @contract] = Enum.filter(log, &String.starts_with?(&1, "ip "))

      File.write!(Path.join(dir, "pids"), "4242\n")
      File.rm!(Path.join(dir, "calls"))
      assert {out, 1, log} = net_ctl(dir, ~w(netns-up kot))
      assert out =~ "processes run in it (4242"
      assert Enum.filter(log, &String.starts_with?(&1, "ip ")) == []
    end

    test "refuses no address, one outside 10.78/16, and one another netns has", %{dir: dir} do
      assert {out, 1, _} = net_ctl(dir, ~w(netns-up kot), env: ~s(TELEGRAM_WEBHOOK_PORT="20005"\n))
      assert out =~ "no BOT_NET_ADDR"

      for bad <- ~w(10.79.0.5 10.78.0.0 10.78.255.255 10.78.256.1 10.78.01.5 10.78.0.5.1 192.168.0.1) do
        assert {out, 1, log} = net_ctl(dir, ~w(netns-up kot), env: ~s(BOT_NET_ADDR="#{bad}"\n))
        assert out =~ "outside 10.78.0.0/16", bad
        assert Enum.filter(log, &String.starts_with?(&1, "ip ")) == []
      end

      File.write!(Path.join(dir, "netns_list"), "other (id: 3)\nkot\n")
      File.rm_rf!(Path.join(dir, "calls"))
      assert {out, 1, log} = net_ctl(dir, ~w(netns-up kot))
      assert out =~ "in use by netns other"
      assert Enum.filter(log, &String.starts_with?(&1, "ip ")) == []
    end

    test "a step that fails takes the half-made netns away", %{dir: dir} do
      File.write!(Path.join(dir, "ip_fail"), "-n kot addr add 10.78.0.5/32 dev eth0")
      assert {out, 1, log} = net_ctl(dir, ~w(netns-up kot))
      assert out =~ "could not set up netns kot"
      assert Enum.take(log, -2) == ["ip netns delete kot", "ip link delete vb5"]
    end
  end

  describe "netns-down" do
    test "deletes the netns; nothing there is fine; refuses while processes run in it", %{dir: dir} do
      assert {_, 0, []} = net_ctl(dir, ~w(netns-down kot))

      File.write!(Path.join(dir, "netns/kot"), "")
      assert {_, 0, ["ip netns delete kot"]} = net_ctl(dir, ~w(netns-down kot))

      File.rm!(Path.join(dir, "calls"))
      File.write!(Path.join(dir, "pids"), "77\n")
      assert {out, 1, []} = net_ctl(dir, ~w(netns-down kot))
      assert out =~ "processes still run in netns kot"
    end
  end

  describe "the netns drop-in" do
    defp dropin(dir), do: Path.join(dir, "units/hermes@kot.service.d/netns.conf")

    test "an isolated bot's start writes it once and starts the unit with it", %{dir: dir} do
      assert {_, 0, log} = net_ctl(dir, ~w(start kot))

      assert File.read!(dropin(dir)) ==
               "[Unit]\nRequires=bot-netns@%i.service\nAfter=bot-netns@%i.service\n" <>
                 "[Service]\nNetworkNamespacePath=#{dir}/netns/%i\n"

      assert index_of(log, "systemctl daemon-reload") < index_of(log, "systemctl start hermes@kot.service")
      refute Enum.any?(log, &(&1 =~ "bot-netns"))

      File.rm!(Path.join(dir, "calls"))
      assert {_, 0, log} = net_ctl(dir, ~w(restart kot))
      refute "systemctl daemon-reload" in log
      assert "systemctl restart hermes@kot.service" in log
    end

    test "a bot back in the host netns loses it, and its netns goes once the unit is down", %{dir: dir} do
      host_env = ~s(TELEGRAM_WEBHOOK_PORT="20005"\n)
      net_ctl(dir, ~w(start kot))
      File.rm!(Path.join(dir, "calls"))
      File.write!(Path.join(dir, "active-bot-netns@kot.service"), "")

      assert {_, 0, log} = net_ctl(dir, ~w(start kot), env: host_env)
      refute File.exists?(dropin(dir))
      stop = index_of(log, "systemctl stop bot-netns@kot.service")
      assert index_of(log, "systemctl daemon-reload") < stop
      assert stop < index_of(log, "systemctl start hermes@kot.service")
    end

    test "a restart out of the netns stops the unit, then the netns, then starts", %{dir: dir} do
      File.write!(Path.join(dir, "netns/kot"), "")
      File.write!(Path.join(dir, "active-hermes@kot.service"), "")
      File.write!(Path.join(dir, "active-bot-netns@kot.service"), "")

      assert {_, 0, log} = net_ctl(dir, ~w(restart kot), env: ~s(OTHER="x"\n))
      down = index_of(log, "systemctl stop hermes@kot.service")
      netns = index_of(log, "systemctl stop bot-netns@kot.service")
      up = index_of(log, "systemctl start hermes@kot.service")
      assert down < netns and netns < up
      refute "systemctl restart hermes@kot.service" in log
    end

    # create runs before every start, while the unit may still run in its netns.
    test "a host-netns bot's start or create never stops bot-netns@ under a running unit", %{dir: dir} do
      File.write!(Path.join(dir, "active-hermes@kot.service"), "")
      File.write!(Path.join(dir, "active-bot-netns@kot.service"), "")

      assert {_, 0, log} = net_ctl(dir, ~w(start kot), env: ~s(OTHER="x"\n))
      refute "systemctl stop bot-netns@kot.service" in log

      assert {out, 0, log} = net_ctl(dir, ~w(create kot), env: ~s(OTHER="x"\n), stdin: ~s(OTHER="x"\n))
      refute "systemctl stop bot-netns@kot.service" in log, out
      refute File.exists?(dropin(dir))

      # Once the unit is down, create lets the netns go.
      File.rm!(Path.join(dir, "active-hermes@kot.service"))
      File.rm!(Path.join(dir, "calls"))
      assert {_, 0, log} = net_ctl(dir, ~w(create kot), stdin: ~s(OTHER="x"\n))
      assert "systemctl stop bot-netns@kot.service" in log
    end
  end

  describe "exec" do
    defp run_line(log), do: Enum.find(log, &String.starts_with?(&1, "systemd-run "))

    test "an isolated bot's job joins its netns, brought up first", %{dir: dir} do
      assert {_, 0, log} = net_ctl(dir, ~w(exec kot /bin/true))
      assert index_of(log, "systemctl start bot-netns@kot.service") < Enum.find_index(log, &String.starts_with?(&1, "systemd-run "))
      assert run_line(log) =~ " -p NetworkNamespacePath=#{dir}/netns/kot -- /bin/true"
    end

    test "a host-netns bot's job stays in the host netns", %{dir: dir} do
      assert {_, 0, log} = net_ctl(dir, ~w(exec kot /bin/true), env: ~s(OTHER="x"\n))
      refute run_line(log) =~ "NetworkNamespacePath"
      refute Enum.any?(log, &(&1 =~ "bot-netns"))
    end

    test "every job reads the bots' resolver file", %{dir: dir} do
      for env <- [~s(BOT_NET_ADDR="10.78.0.5"\n), ~s(OTHER="x"\n)] do
        {_, 0, log} = net_ctl(dir, ~w(exec kot /bin/true), env: env)
        assert run_line(log) =~ " -p BindReadOnlyPaths=/usr/local/share/bot-net/resolv.conf:/run/systemd/resolve/stub-resolv.conf "
        File.rm!(Path.join(dir, "calls"))
      end
    end
  end

  # Bot storage spec D2.1: hermes's `storage gc` as the bot, only while it is down.
  describe "storage-gc" do
    defp gc_tree(dir) do
      File.mkdir_p!(Path.join(dir, "opt/hermes/hermes_cli"))
      File.write!(Path.join(dir, "opt/hermes/hermes_cli/storage_gc.py"), "")
    end

    test "runs the bot's own hermes as exec does, under the exclusive lock, with a time limit", %{dir: dir} do
      gc_tree(dir)
      assert {_, 0, log} = net_ctl(dir, ~w(storage-gc kot))
      assert "flock -x -n 9" in log
      refute Enum.any?(log, &String.starts_with?(&1, "flock -s"))
      line = Enum.find(log, &String.starts_with?(&1, "systemd-run "))
      assert line =~ "--uid=bot-kot"
      assert line =~ " -p RuntimeMaxSec=30 -- #{dir}/opt/hermes/.venv/bin/hermes storage gc"
      assert line =~ " -p NetworkNamespacePath=#{dir}/netns/kot "
      assert index_of(log, "flock -x -n 9") < Enum.find_index(log, &String.starts_with?(&1, "systemd-run "))
    end

    test "the lock held (a sandbox runs or starts): exit 4, nothing run", %{dir: dir} do
      gc_tree(dir)
      File.write!(Path.join(dir, "flock-busy"), "")
      assert {out, 4, log} = net_ctl(dir, ~w(storage-gc kot))
      assert out =~ ~s("error": "busy")
      refute Enum.any?(log, &String.starts_with?(&1, "systemd-run "))
    end

    test "a native unit that is up (it holds no lock): exit 4", %{dir: dir} do
      gc_tree(dir)
      File.write!(Path.join(dir, "active-hermes@kot.service"), "")
      assert {out, 4, log} = net_ctl(dir, ~w(storage-gc kot))
      assert out =~ ~s("error": "running")
      refute Enum.any?(log, &String.starts_with?(&1, "systemd-run "))
    end

    test "a unit starting or stopping is not down: exit 4", %{dir: dir} do
      gc_tree(dir)

      for state <- ~w(activating deactivating reloading) do
        File.write!(Path.join(dir, "state-hermes@kot.service"), state <> "\n")
        assert {out, 4, _} = net_ctl(dir, ~w(storage-gc kot))
        assert out =~ ~s("error": "running")
      end

      File.write!(Path.join(dir, "state-hermes@kot.service"), "failed\n")
      assert {_, 0, _} = net_ctl(dir, ~w(storage-gc kot))
    end

    test "a broken per-bot tree file is an error, not an older hermes", %{dir: dir} do
      gc_tree(dir)
      File.mkdir_p!(Path.join(dir, "bot-root/kot"))
      File.write!(Path.join(dir, "bot-root/kot/hermes-tree"), "/data/opt/hermes-gone\n")
      assert {out, 1, log} = net_ctl(dir, ~w(storage-gc kot))
      assert out =~ "bad_tree"
      refute Enum.any?(log, &String.starts_with?(&1, "systemd-run "))
    end

    test "a tree without storage gc: exit 5, nothing run", %{dir: dir} do
      assert {out, 5, log} = net_ctl(dir, ~w(storage-gc kot))
      assert out =~ "no_storage_gc"
      refute Enum.any?(log, &String.starts_with?(&1, "systemd-run "))
    end

    test "takes no arguments", %{dir: dir} do
      gc_tree(dir)
      assert {out, 1, _} = net_ctl(dir, ~w(storage-gc kot rm -rf /))
      assert out =~ "usage"
    end
  end

  # Each bot on its own minimal root (gVisor phase 2): root.conf and exec's
  # root arguments come from one function, root_props.
  describe "the root image" do
    @root_env ~s(TELEGRAM_WEBHOOK_PORT="20005"\nBOT_NET_ADDR="10.78.0.5"\nBOT_ROOT="20261201"\n)

    defp root_dropin(dir), do: Path.join(dir, "units/hermes@kot.service.d/root.conf")

    defp image(dir) do
      File.mkdir_p!(Path.join(dir, "opt/root-20261201"))
      Path.join(dir, "opt/root-20261201")
    end

    # root_props' output, run alone with the same stubs' paths.
    defp props(dir) do
      script =
        for f <- ~w(root_props root_mounts), into: "" do
          [fun] = Regex.run(~r/^#{f}\(\) \{.*?^\}\n/ms, File.read!(@ctl))
          fun
        end

      body = """
      die() { echo "$*" >&2; exit 1; }
      bot_net_addr() { echo 10.78.0.5; }
      ROOTS_DIR=#{dir}/opt ROOT_STATE=#{dir}/bot-root SOFFICE_SHIM=/usr/local/bin/soffice
      BOT_TOOLS=/usr/local/lib/bot-tools name=kot
      #{script}
      root_props 20261201
      """

      {out, 0} = System.cmd("bash", ["-c", body], stderr_to_stdout: true)
      String.split(out, "\n", trim: true)
    end

    defp run_args(dir), do: File.read!(Path.join(dir, "run_args")) |> String.split("\n", trim: true)

    # `-p` values of a systemd-run argument list, as {key, value}.
    defp p_args(args) do
      args
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(fn [flag, _] -> flag == "-p" end)
      |> Enum.map(fn [_, kv] -> kv |> String.split("=", parts: 2) |> List.to_tuple() end)
    end

    test "a start writes root.conf from root_props, and the bot's own passwd and group", %{dir: dir} do
      image = image(dir)
      assert {out, 0, log} = net_ctl(dir, ~w(start kot), env: @root_env)

      assert File.read!(root_dropin(dir)) == Enum.join(["[Service]" | props(dir)], "\n") <> "\n", out
      assert hd(props(dir)) == "RootDirectory=#{image}"
      assert "InaccessiblePaths=" in props(dir)
      assert index_of(log, "systemctl daemon-reload") < index_of(log, "systemctl start hermes@kot.service")

      assert File.read!(Path.join(dir, "bot-root/kot/passwd")) ==
               "root:x:0:0:root:/root:/usr/sbin/nologin\n" <>
                 "nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n" <>
                 "bot-kot:x:990:990::#{dir}/tenants/kot/home:/bin/bash\n"

      assert File.read!(Path.join(dir, "bot-root/kot/group")) == "root:x:0:\nnogroup:x:65534:\nbot-kot:x:990:\n"

      # Unchanged: no second daemon-reload.
      File.rm!(Path.join(dir, "calls"))
      assert {_, 0, log} = net_ctl(dir, ~w(restart kot), env: @root_env)
      refute "systemctl daemon-reload" in log
    end

    test "exec on a root bot passes exactly root_props, and none of the host masks", %{dir: dir} do
      image(dir)
      assert {out, 0, _} = net_ctl(dir, ~w(exec kot /bin/true), env: @root_env)
      pairs = p_args(run_args(dir))
      root_pairs = Enum.map(props(dir), &(&1 |> String.split("=", parts: 2) |> List.to_tuple()))

      assert Enum.filter(pairs, &(&1 in root_pairs)) == root_pairs, out
      # Its only InaccessiblePaths is root_props' reset.
      assert Enum.filter(pairs, &match?({"InaccessiblePaths", _}, &1)) == [{"InaccessiblePaths", ""}]
    end

    # systemd makes a missing mount target in the image, which every bot
    # shares; and a mount source or target is in /proc/self/mountinfo.
    test "every mount of a root job lands where the image has a place for it, and none names druzhok",
         %{dir: dir} do
      image(dir)
      assert {_, 0, _} = net_ctl(dir, ~w(exec kot /bin/true), env: @root_env)
      tenant = "#{dir}/tenants/kot"

      fixed = ~w(/run /var /usr/local/sbin /etc/passwd /etc/group /usr/local/bin/soffice
                 /usr/local/bin/libreoffice /usr/local/lib/bot-tools)

      mount_keys = ~w(BindPaths BindReadOnlyPaths TemporaryFileSystem InaccessiblePaths ReadWritePaths RootDirectory)

      mounts = Enum.filter(p_args(run_args(dir)), fn {k, _} -> k in mount_keys end)
      assert mounts != []

      for {key, value} <- mounts, value != "" do
        value = String.replace(value, tenant, "/data/tenants/kot")
        refute value =~ ~r/druzhok/i, "#{key}=#{value}"

        unless key == "RootDirectory" do
          parts = value |> String.trim_leading("-") |> String.split(":")

          target =
            case {key, parts} do
              {"TemporaryFileSystem", [path | _]} -> path
              {_, [_src, dst | _]} -> dst
              {_, [path]} -> path
            end

          assert String.starts_with?(target, ["/data/", "/proc/", "/sys/", "/run/", "/var/"]) or
                   target in ["/data" | fixed],
                 "#{key}=#{value}: #{target} is not a place the image has"
        end
      end
    end

    test "BOT_ROOT without BOT_NET_ADDR, a bad date, or a missing image are refused", %{dir: dir} do
      image(dir)

      for {env, msg} <- [
            {~s(BOT_ROOT="20261201"\n), "without BOT_NET_ADDR"},
            {~s(BOT_NET_ADDR="10.78.0.5"\nBOT_ROOT="2026-12-01"\n), "not a date"},
            {~s(BOT_NET_ADDR="10.78.0.5"\nBOT_ROOT="20250101"\n), "no root image"}
          ] do
        assert {out, 1, log} = net_ctl(dir, ~w(start kot), env: env)
        assert out =~ msg
        refute "systemctl start hermes@kot.service" in log
        refute File.exists?(root_dropin(dir))

        assert {out, 1, _} = net_ctl(dir, ~w(exec kot /bin/true), env: env)
        assert out =~ msg
        File.rm(Path.join(dir, "calls"))
      end
    end

    test "a bot back on the host's root loses root.conf and its passwd", %{dir: dir} do
      image(dir)
      net_ctl(dir, ~w(start kot), env: @root_env)
      assert File.exists?(root_dropin(dir))
      File.rm!(Path.join(dir, "calls"))

      assert {_, 0, log} = net_ctl(dir, ~w(start kot))
      refute File.exists?(root_dropin(dir))
      refute File.exists?(Path.join(dir, "bot-root/kot"))
      # netns.conf stays, and the dir with it.
      assert File.exists?(dropin(dir))
      assert index_of(log, "systemctl daemon-reload") < index_of(log, "systemctl start hermes@kot.service")

      # A host-root exec keeps the host masks.
      assert {_, 0, _} = net_ctl(dir, ~w(exec kot /bin/true))
      assert {"InaccessiblePaths", "/etc/druzhok"} in p_args(run_args(dir))
      refute Enum.any?(p_args(run_args(dir)), &match?({"RootDirectory", _}, &1))
    end

    test "destroy removes root.conf, the passwd dir, and then the drop-in dir", %{dir: dir} do
      image(dir)
      net_ctl(dir, ~w(start kot), env: @root_env)
      assert {_, 0, _} = net_ctl(dir, ~w(destroy kot), env: @root_env)
      refute File.exists?(Path.join(dir, "units/hermes@kot.service.d"))
      refute File.exists?(Path.join(dir, "bot-root/kot"))
    end
  end

  test "destroy removes the drop-in and the netns only after the bot's processes are killed", %{dir: dir} do
    File.write!(Path.join(dir, "active-bot-netns@kot.service"), "")
    net_ctl(dir, ~w(start kot))
    File.rm!(Path.join(dir, "calls"))

    assert {_, 0, log} = net_ctl(dir, ~w(destroy kot))
    kill = index_of(log, "pkill -KILL -U bot-kot")
    netns = index_of(log, "systemctl stop bot-netns@kot.service")
    assert index_of(log, "systemctl stop hermes@kot.service") < kill
    assert kill < netns
    refute File.exists?(dropin(dir))
  end

  # create rewrites the env file from stdin: never the way to set a limit.
  test "create is unchanged: it sets no limit" do
    [create] = Regex.run(~r/^  create\)\n.*?^    ;;\n/ms, File.read!(@ctl))
    refute create =~ "quota"
  end
end
