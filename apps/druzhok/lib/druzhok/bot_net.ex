defmodule Druzhok.BotNet do
  @moduledoc """
  A bot's own network (gVisor phase 1). A bot with `instances.net_isolated`
  runs in the network namespace `/run/netns/<name>` with one veth to the host;
  its address there, `10.78.<id div 256>.<id rem 256>`, is unique and is the
  bot's identity on this host. It reaches druzhok and DNS on the gateway
  `10.77.0.1` (dummy `druzhok0`) and Telegram through the host
  (`ops/nftables-druzhok.nft`), nothing else. `druzhok-ctl` builds the netns
  from `BOT_NET_ADDR` in the bot's env file (`Runtime.Hermes.env_vars/1`).

  What the running bot was started with is `started_net_isolated`: everything
  that must match the running process (the relay's target, the docs
  converter's caller) reads that column, never `net_isolated`.
  """

  import Bitwise

  @gateway "10.77.0.1"
  @max_id 65_534

  @doc "The bots' gateway on the host: druzhok, DNS."
  def gateway, do: @gateway

  @doc "The bot's address in its netns, or nil when its id is out of range."
  def addr(%{id: id}) when is_integer(id) and id >= 1 and id <= @max_id,
    do: "10.78.#{id >>> 8}.#{id &&& 255}"

  def addr(_), do: nil

  @doc """
  Whether a start of this bot puts it in its own netns: the switch is on, its
  id has an address, and the host backend has netns (`Host.Systemd`;
  `Host.Process` has none).
  """
  def isolate?(instance) do
    Map.get(instance, :net_isolated) == true and addr(instance) != nil and
      Druzhok.Host.net_isolation?()
  end

  @doc """
  The bot whose address `ip` is (a tuple or a dotted string), among bots
  started in their own netns; nil for anything else. Only a process in that
  bot's netns can send from it: the host drops a source address that is not
  routed to the veth it came in on.
  """
  def instance_for_addr(ip) do
    with {:ok, id} <- id_of(ip),
         %Druzhok.Instance{started_net_isolated: true} = inst <-
           Druzhok.Repo.get(Druzhok.Instance, id) do
      inst
    else
      _ -> nil
    end
  end

  @doc "The id an address in the bots' range stands for: `{:ok, id}` or `:error`."
  def id_of({10, 78, c, d}) when c in 0..255 and d in 0..255 do
    case c * 256 + d do
      id when id >= 1 and id <= @max_id -> {:ok, id}
      _ -> :error
    end
  end

  def id_of(ip) when is_binary(ip) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, {_, _, _, _} = tuple} -> id_of(tuple)
      _ -> :error
    end
  end

  def id_of(_), do: :error
end
