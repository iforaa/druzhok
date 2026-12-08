defmodule Druzhok.Ops.BotDnsTest do
  @moduledoc """
  Static checks on the bots' resolver (`ops/bot-net/bot-dns.conf` and
  `bot-dns.service`): it answers api.telegram.org only, on the bots' gateway
  only, logs no queries and starts under ProtectSystem=strict.
  """
  use ExUnit.Case, async: true

  @ops Path.expand("../../../../ops", __DIR__)

  defp lines(file) do
    Path.join(@ops, file)
    |> File.read!()
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  end

  defp conf, do: lines("bot-net/bot-dns.conf")
  defp key(line), do: line |> String.split("=", parts: 2) |> hd()

  test "the one name forwarded is api.telegram.org, to resolved's stub" do
    # Subdomains are answered here (NXDOMAIN), never forwarded.
    assert Enum.filter(conf(), &(key(&1) in ~w(server local address rev-server))) ==
             ["server=/api.telegram.org/127.0.0.53", "local=/*.api.telegram.org/"]

    # No upstream from resolv.conf, no host names, no files watched, no CHAOS answers.
    for line <- ~w(no-resolv no-hosts no-poll domain-needed bogus-priv stop-dns-rebind filter-AAAA no-ident) do
      assert line in conf()
    end

    refute Enum.any?(conf(), &(key(&1) in ~w(resolv-file addn-hosts conf-dir conf-file servers-file)))
  end

  test "it listens on the bots' gateway only" do
    assert Enum.filter(conf(), &(key(&1) in ~w(listen-address interface port))) == ["listen-address=10.77.0.1"]
    assert "bind-dynamic" in conf()
    assert "except-interface=lo" in conf()
  end

  # log-queries takes an optional value and any value turns logging on.
  test "no query logging and no DHCP" do
    refute Enum.any?(conf(), &(key(&1) in ~w(log-queries log-facility log-dhcp)))
    refute Enum.any?(conf(), &String.starts_with?(&1, "dhcp"))
  end

  # ProtectSystem=strict makes /run read-only: a pid file there kills the start.
  # Not nobody: gVisor sandboxes run as nobody on the host. Not bot-*:
  # druzhok-ctl puts every bot-* uid in bot_uids, and a bot's DNS may go only
  # to 10.77.0.1, so dnsmasq's own lookups to 127.0.0.53 would be dropped.
  test "no pid file, and it drops to a user of its own that is not a bot" do
    assert "pid-file=" in conf()
    assert "user=cleo-dns" in conf()
    assert "group=cleo-dns" in conf()
    assert File.read!(Path.join(@ops, "bootstrap.sh")) =~ "useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-dns"

    for line <- conf(), key(line) in ~w(user group) do
      refute line =~ ~r/=(bot-|nobody$|nogroup$)/, line
    end

    assert File.read!(Path.join(@ops, "druzhok-ctl")) =~ ~S|case "$uname" in bot-*) ;;|
  end

  test "the unit runs dnsmasq on this config, hardened" do
    unit = lines("bot-net/bot-dns.service")

    for line <- [
          "ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --conf-file=/usr/local/share/bot-net/bot-dns.conf",
          "After=systemd-networkd.service",
          "Before=druzhok.service",
          "Restart=always",
          "CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_SETUID CAP_SETGID",
          "NoNewPrivileges=yes",
          "ProtectSystem=strict",
          "ProtectHome=yes",
          "PrivateTmp=yes",
          "MemoryMax=64M",
          "TasksMax=8",
          "WantedBy=multi-user.target"
        ] do
      assert line in unit
    end

    refute Enum.any?(unit, &String.starts_with?(&1, "ReadWritePaths="))
  end

  # A bot on the host root can read both files.
  test "neither file a bot can read names the platform" do
    for file <- ~w(bot-net/bot-dns.conf bot-net/resolv.conf) do
      refute File.read!(Path.join(@ops, file)) =~ ~r/druzhok/i, "#{file} names druzhok"
    end
  end

  # enable --now leaves a running unit on its old config.
  test "bootstrap restarts bot-dns, so a re-run loads a changed config" do
    assert File.read!(Path.join(@ops, "bootstrap.sh")) =~ "systemctl restart bot-dns.service"
  end

  test "resolved no longer answers on the gateway" do
    refute File.exists?(Path.join(@ops, "bot-net/resolved-bot-net.conf"))
    refute File.read!(Path.join(@ops, "bootstrap.sh")) =~ "DNSStubListenerExtra"
  end
end
