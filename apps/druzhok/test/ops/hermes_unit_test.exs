defmodule Druzhok.Ops.HermesUnitTest do
  @moduledoc "Static checks on the sandbox and CPU lines of the bots' systemd files."
  use ExUnit.Case, async: true

  @ops Path.expand("../../../../ops", __DIR__)

  defp directives(file) do
    Path.join(@ops, file)
    |> File.read!()
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  end

  test "a bot sees only its own processes and has its own IPC namespace" do
    lines = directives("hermes@.service")

    for line <- ~w(ProtectProc=invisible PrivateIPC=yes) do
      assert line in lines
    end
  end

  test "a bot cannot reach the host's D-Bus or snapd sockets" do
    lines = directives("hermes@.service")

    assert "InaccessiblePaths=-/run/dbus -/run/snapd.socket -/run/snapd-snap.socket" in lines
  end

  # Under it psutil's children() raises, so killing a background job can leave its
  # child running, and that process keeps the bot from sleeping.
  test "a bot keeps /proc's host-wide files: ProcSubset stays off" do
    refute Enum.any?(directives("hermes@.service"), &String.starts_with?(&1, "ProcSubset="))
  end

  # Visibility spec (2026-11-27): /data, /run, /var and cgroups are emptied and
  # only what the bot needs is bound back; platform dirs are hidden whole.
  test "a bot sees only its own dir and the runtime under /data" do
    lines = directives("hermes@.service")

    for line <- [
          "TemporaryFileSystem=/data:ro",
          "BindReadOnlyPaths=/data/opt",
          "BindPaths=/data/tenants/%i",
          "TemporaryFileSystem=/run:ro /var:ro",
          "TemporaryFileSystem=/usr/local/sbin:ro",
          "InaccessiblePaths=/etc/druzhok /etc/caddy /etc/systemd -/etc/nftables.d -/etc/nftables.conf",
          "InaccessiblePaths=-/usr/local/lib/druzhok -/opt/druzhok-fetch"
        ] do
      assert line in lines
    end
  end

  # With /run empty, READY=1 and the watchdog need the notify socket, and DNS
  # the file /etc/resolv.conf links to: the bots' own, naming the gateway, which
  # bots in their own netns and in the host's both reach.
  test "the notify socket and the bots' resolver file are bound" do
    assert "BindReadOnlyPaths=/run/systemd/notify /usr/local/share/bot-net/resolv.conf:/run/systemd/resolve/stub-resolv.conf" in
             directives("hermes@.service")

    resolv = File.read!(Path.join(@ops, "bot-net/resolv.conf"))
    assert resolv =~ ~r/^nameserver 10\.77\.0\.1$/m
    assert [_] = Regex.scan(~r/^nameserver /m, resolv)
    # The source path shows in the bot's mountinfo.
    refute "/usr/local/share/bot-net/resolv.conf" =~ "druzhok"
  end

  # The unit gets its netns from druzhok-ctl's drop-in, never the template.
  test "the template joins no netns of its own" do
    refute Enum.any?(directives("hermes@.service"), &String.starts_with?(&1, "NetworkNamespacePath="))
    refute Enum.any?(directives("hermes@.service"), &String.starts_with?(&1, "PrivateNetwork="))
  end

  test "bot-netns@ is a oneshot that stays up and runs netns-up and netns-down" do
    lines = directives("bot-netns@.service")

    for line <- [
          "Type=oneshot",
          "RemainAfterExit=yes",
          "ExecStart=/usr/local/sbin/druzhok-ctl netns-up %i",
          "ExecStop=/usr/local/sbin/druzhok-ctl netns-down %i"
        ] do
      assert line in lines
    end
  end

  test "the gateway is a dummy with 10.77.0.1, the rest of the bots' range unreachable" do
    assert "Kind=dummy" in directives("systemd-network/50-druzhok0.netdev")
    network = directives("systemd-network/50-druzhok0.network")
    assert "Address=10.77.0.1/32" in network
    assert "Destination=10.78.0.0/16" in network
    assert "Type=unreachable" in network
    assert "DNSStubListenerExtra=10.77.0.1" in directives("bot-net/resolved-bot-net.conf")
    assert directives("sysctl/60-bot-net.conf") == ["net.ipv4.ip_forward = 1"]
  end

  test "druzhok listens beyond loopback, for the bots' gateway" do
    assert Enum.any?(directives("druzhok.service"), &(&1 =~ ~r/^Environment=.*\bPHX_BIND_ALL=1\b/))
  end

  # On systemd 255 ProtectControlGroups=yes wins over a tmpfs at the same path.
  test "cgroups: an empty tree plus the unit's own, not ProtectControlGroups=yes" do
    lines = directives("hermes@.service")

    assert "ProtectControlGroups=no" in lines
    refute "ProtectControlGroups=yes" in lines
    assert "TemporaryFileSystem=/sys/fs/cgroup:ro" in lines
    assert "BindReadOnlyPaths=/sys/fs/cgroup/system.slice/system-hermes.slice/%n" in lines
  end

  # A lower quota slows cold starts; the weight yields only under contention.
  test "bots keep one full core and yield under contention" do
    lines = directives("hermes@.service")

    assert "CPUQuota=100%" in lines
    assert "CPUWeight=50" in lines
  end

  test "the slice yields too: it is the slice that competes with druzhok and the demo" do
    assert "CPUWeight=50" in directives("system-hermes.slice")
  end
end
