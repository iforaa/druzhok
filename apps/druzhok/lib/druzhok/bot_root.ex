defmodule Druzhok.BotRoot do
  @moduledoc """
  Each bot on its own minimal root (gVisor phase 2). A bot with
  `instances.root_image` (a date `YYYYMMDD`) runs on `/data/opt/root-<date>`,
  an image `ops/build-root` makes from an allowlist: no host `/usr`, `/etc` or
  `/opt`, and a passwd with only root, nobody and the bot. `druzhok-ctl` puts
  the bot on it from `BOT_ROOT` in its env file (the drop-in `root.conf`), and
  `druzhok-ctl exec` runs on the same root.

  A root needs the bot's own netns (`Druzhok.BotNet`): the host netns shows the
  neighbours' sockets. Saving a root on a bot without `net_isolated` is refused,
  and so is a start of one (druzhok-ctl refuses `BOT_ROOT` without
  `BOT_NET_ADDR` too). `Host.Process` has no roots, so there it is ignored.

  What the running bot was started on is `started_root_image`.
  """

  import Ecto.Changeset

  @doc """
  The image date a start of this bot runs on, or nil for the host's root.
  Raises for a root without the bot's own netns, so the start fails with the
  reason instead of running without the root the operator chose.
  """
  def image(instance) do
    case Map.get(instance, :root_image) do
      date when is_binary(date) and date != "" ->
        cond do
          not Druzhok.Host.net_isolation?() -> nil
          Druzhok.BotNet.isolate?(instance) -> date
          true -> raise "root_image #{date} needs net_isolated: a root image runs only in the bot's own netns"
        end

      _ ->
        nil
    end
  end

  @doc "The env var druzhok-ctl reads: `BOT_ROOT`, only for a bot with a root."
  def env(instance) do
    case image(instance) do
      nil -> %{}
      date -> %{"BOT_ROOT" => date}
    end
  end

  @doc "Changeset check: a root image only together with net_isolated."
  def validate_netns(changeset) do
    root = get_field(changeset, :root_image)

    if root not in [nil, ""] and get_field(changeset, :net_isolated) != true do
      add_error(changeset, :root_image, "needs net_isolated=true (a root image runs only in the bot's own netns)")
    else
      changeset
    end
  end
end
