defmodule Druzhok.BotSandbox do
  @moduledoc """
  Each bot in its own gVisor sandbox (gVisor phase 3). A bot with
  `instances.runtime` = `gvisor` runs under runsc: its syscalls go to gVisor's
  kernel, not the host's, and it sees that kernel, the host name `bot`, no
  host CPU model and its own memory limit. `druzhok-ctl` builds the sandbox
  from `BOT_RUNTIME` in the env file (the drop-in `zz-gvisor.conf`, whose
  `sandbox-run` writes the OCI bundle), on the bot's root image
  (`Druzhok.BotRoot`) in its own netns (`Druzhok.BotNet`): both are required.

  Saving `runtime=gvisor`, or a new `root_image` on a gvisor bot, is refused
  unless the host can run it on that image (`Host.sandbox_check/1`, which is
  `druzhok-ctl root-check`: runsc installed, the image has tini). A start of
  a gvisor bot without its root or netns raises, so it fails with the reason.
  `Host.Process` has no sandboxes: there every bot runs natively.

  What the running bot was started with is `started_runtime`.
  """

  import Ecto.Changeset

  @runtimes ~w(native gvisor)

  def runtimes, do: @runtimes

  @doc """
  The runtime a start of this bot runs in: `"gvisor"` or `"native"`. Raises
  for gvisor without a root image or the bot's own netns.
  """
  def runtime(instance) do
    cond do
      Map.get(instance, :runtime) != "gvisor" -> "native"
      not Druzhok.Host.net_isolation?() -> "native"
      Druzhok.BotRoot.image(instance) == nil -> raise "runtime gvisor needs root_image: a sandbox runs only on a root image"
      true -> "gvisor"
    end
  end

  def gvisor?(instance), do: runtime(instance) == "gvisor"

  @doc """
  The env vars druzhok-ctl and hermes read for a gvisor bot: `BOT_RUNTIME`,
  and the fork's switch that allows WAL on the sandbox's mounts (inside one
  sandbox every access goes through one sentry, so WAL is safe). None for a
  native bot.
  """
  def env(instance) do
    if gvisor?(instance),
      do: %{"BOT_RUNTIME" => "gvisor", "HERMES_ALLOW_WAL_ON_SANDBOX_FS" => "1"},
      else: %{}
  end

  @doc "Changeset check: gvisor only with a root image and net_isolated."
  def validate(changeset) do
    if get_field(changeset, :runtime) == "gvisor" and
         (get_field(changeset, :root_image) in [nil, ""] or get_field(changeset, :net_isolated) != true) do
      add_error(changeset, :runtime, "gvisor needs root_image and net_isolated=true (a sandbox runs on a root image in the bot's own netns)")
    else
      changeset
    end
  end

  @doc """
  Before a save: a change that makes the bot gvisor, or gives a gvisor bot a
  new root image, needs a host that can run it on that image. `:ok` or
  `{:error, {:sandbox_check, date, why}}`.
  """
  def check_change(instance, changes) do
    runtime = Map.get(changes, :runtime, Map.get(instance, :runtime))
    image = Map.get(changes, :root_image, Map.get(instance, :root_image))

    moving? =
      Map.get(instance, :runtime) != "gvisor" or Map.get(instance, :root_image) != image

    cond do
      runtime != "gvisor" or not moving? -> :ok
      image in [nil, ""] -> :ok
      true ->
        case Druzhok.Host.sandbox_check(image) do
          :ok -> :ok
          {:error, why} -> {:error, {:sandbox_check, image, why}}
        end
    end
  end
end
