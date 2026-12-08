defmodule Druzhok.Ops.NftablesTest do
  @moduledoc """
  Static checks on `ops/nftables-druzhok.nft`. There is no nft on a dev
  machine, so these read the ruleset as text and hold the one invariant the
  egress policy rests on: a bot uid is never allowed out to "anywhere".
  """
  use ExUnit.Case, async: true

  @ruleset Path.expand("../../../../ops/nftables-druzhok.nft", __DIR__)

  # Rules that apply to bot uids: the body of chain `bot_egress`, comments and
  # blanks dropped.
  defp bot_rules do
    @ruleset
    |> File.read!()
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.drop_while(&(not String.starts_with?(&1, "chain bot_egress")))
    |> Enum.drop(1)
    |> Enum.take_while(&(&1 != "}"))
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  end

  defp set_elements(name) do
    [_, body] = Regex.run(~r/set #{name} \{.*?elements = \{(.*?)\}/s, File.read!(@ruleset))
    body |> String.split(",") |> Enum.map(&String.trim/1)
  end

  test "bot uids, and only they, are sent through bot_egress" do
    assert File.read!(@ruleset) =~ ~r/type filter hook output priority 0; policy accept;\s+meta skuid @bot_uids jump bot_egress\s+\}/
  end

  test "the bot section is found and ends in a drop" do
    assert [_ | _] = rules = bot_rules()
    assert List.last(rules) =~ ~r/\bdrop$/
  end

  test "every accept rule for bots is pinned to a destination" do
    for rule <- bot_rules(), rule =~ ~r/\baccept$/ do
      assert rule =~ ~r/^ip6? daddr /, "bot accept rule has no destination: #{rule}"
    end
  end

  test "DNS is allowed over udp and tcp, to the resolver set only" do
    dns = Enum.filter(bot_rules(), &(&1 =~ "dport 53"))

    assert Enum.sort(dns) == [
             "ip daddr @resolvers4 tcp dport 53 accept",
             "ip daddr @resolvers4 udp dport 53 accept"
           ]
  end

  test "the webhook reply rule is keyed on uid and port and matches replies only" do
    assert ["ip daddr 127.0.0.1 meta skuid . tcp sport @bot_webhook ct direction reply accept"] =
             Enum.filter(bot_rules(), &(&1 =~ "bot_webhook"))

    assert File.read!(@ruleset) =~ "set bot_webhook { type uid . inet_service; }"
  end

  # bot-dns.service on the bots' gateway answers api.telegram.org only.
  # resolved's stubs on loopback recurse every name, so no bot may ask them.
  test "the resolver set is the bots' gateway only, not resolved's stubs" do
    assert set_elements("resolvers4") == ["10.77.0.1"]
  end

  test "a bot in the host netns reaches the proxy on loopback and on the gateway" do
    for rule <- ["ip daddr 127.0.0.1 tcp dport 4000 accept", "ip daddr 10.77.0.1 tcp dport 4000 accept"] do
      assert rule in bot_rules()
    end
  end

  # gVisor phase 1: bots in their own netns, judged on input and forward.

  # A chain's lines: its hook line first, comments and blanks dropped.
  defp chain(name) do
    [_, body] = Regex.run(~r/^  chain #{name} \{\n(.*?)^  \}/ms, File.read!(@ruleset))

    body
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  end

  defp accepts(rules), do: Enum.filter(rules, &(&1 =~ ~r/\baccept$/))

  test "the table is deleted and recreated in one transaction, NAT included" do
    text = File.read!(@ruleset)
    statements =
      text
      |> String.split("\n")
      |> Enum.reject(&(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#")))

    assert ["table inet druzhok {}", "delete table inet druzhok", "table inet druzhok {" | _] = statements
    # No other table: the NAT chain lives in this one, so a load is all or nothing.
    assert Regex.scan(~r/^table\s+(\S+\s+\S+)/m, text, capture: :all_but_first) |> Enum.uniq() == [["inet druzhok"]]
    refute text =~ ~r/^\s*flush\b/m
    # The members are added live, never written here.
    refute text =~ ~r/^\s*add element/m
    refute text =~ ~r/set bot_uids \{[^}]*elements/
  end

  test "bot_in leaves anything not from a bot's veth alone, then lets bots reach the gateway only" do
    assert [hook, first | rest] = chain("bot_in")
    assert hook == "type filter hook input priority filter - 10; policy accept;"
    assert first == ~s(iifname != "vb*" accept)
    assert List.last(rest) == "counter drop"

    for rule <- accepts(rest), rule != "ct state established,related accept" do
      assert rule =~ ~r/^ip daddr 10\.77\.0\.1 (tcp|udp) dport (4000|53) accept$/, "bot_in accepts: #{rule}"
    end

    assert Enum.sort(accepts(rest)) ==
             Enum.sort([
               "ct state established,related accept",
               "ip daddr 10.77.0.1 tcp dport 4000 accept",
               "ip daddr 10.77.0.1 udp dport 53 accept",
               "ip daddr 10.77.0.1 tcp dport 53 accept"
             ])

    # Anti-spoof, after the pass-through: a drop before it would hit sshd.
    assert "fib saddr . iif oif missing drop" in rest
  end

  # A bot's DNS is limited per source address. The meter comes after the
  # anti-spoof check (a bot cannot spend another's allowance) and before the
  # established accept (a UDP flow on one port or a TCP connection is counted).
  test "bot_in meters each bot's DNS before anything is accepted" do
    rules = chain("bot_in")

    meter =
      ~s(ip daddr 10.77.0.1 meta l4proto { tcp, udp } th dport 53 meter bot_dns { ip saddr limit rate over 50/second burst 100 packets } drop)

    assert [_hook, ~s(iifname != "vb*" accept), "fib saddr . iif oif missing drop", ^meter, "ct state established,related accept" | _] =
             rules
  end

  test "bot_fwd passes traffic that touches no veth and lets bots out to Telegram 443 only" do
    assert [hook, est, pass | rest] = chain("bot_fwd")
    assert hook == "type filter hook forward priority filter; policy accept;"
    assert est == "ct state established,related accept"
    assert pass == ~s(iifname != "vb*" oifname != "vb*" accept)
    assert List.last(rest) == "counter drop"

    assert [tg] = accepts(rest)
    assert tg =~ ~r/^iifname "vb\*" ip daddr @telegram4 tcp dport 443 .*accept$/
  end

  test "what bots send out leaves from the host's address" do
    assert [hook, "ip saddr 10.78.0.0/16 masquerade"] = chain("bot_nat")
    assert hook == "type nat hook postrouting priority srcnat; policy accept;"
  end

  # Loading the file alone empties the sets: only druzhok-ctl nft-reload loads it.
  test "bootstrap loads the table only through druzhok-ctl nft-reload" do
    bootstrap = File.read!(Path.expand("../../../../ops/bootstrap.sh", __DIR__))
    assert bootstrap =~ "/usr/local/sbin/druzhok-ctl nft-reload\n"
    refute bootstrap =~ ~r/nft -f \/etc\/nftables\.d\/druzhok\.nft/
    refute bootstrap =~ "nft delete table inet druzhok"
    # Forwarding goes on only once bot_fwd is there.
    {reload, _} = :binary.match(bootstrap, "druzhok-ctl nft-reload\n")
    {fwd, _} = :binary.match(bootstrap, "sysctl -q -p /etc/sysctl.d/60-bot-net.conf")
    assert reload < fwd
  end
end
