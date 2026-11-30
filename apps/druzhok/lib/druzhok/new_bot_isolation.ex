defmodule Druzhok.NewBotIsolation do
  @moduledoc """
  The isolation a new bot is created with (gVisor phases 1-3 for every new
  bot). `BotManager.create/2`, the one place a bot row is inserted, asks
  `attrs/0` before anything else is spent (ruoc account, invite).

  Off (config `:new_bot_isolation` false, the default, so dev and test keep
  native bots): no attrs, the schema defaults hold. On (prod,
  `NEW_BOT_ISOLATION=gvisor` in druzhok.env): `net_isolated: true`, the newest
  root image under `:roots_dir` (`/data/opt/root-<YYYYMMDD>`, `ops/build-root`)
  and `runtime: "gvisor"`, after the same host check `ops/druzhok set` makes
  (`Host.sandbox_check/1`: runsc installed, the image has tini).

  Fail safe: on, but no image or a failed check, refuses the creation
  (`{:error, :isolation_unavailable}`) rather than make a native bot, and
  tells the operator (at most once an hour). The person is asked to try later.
  """

  require Logger

  @alert_every_s 3600

  def enabled?, do: Application.get_env(:druzhok, :new_bot_isolation, false) == true

  def roots_dir, do: Application.get_env(:druzhok, :roots_dir, "/data/opt")

  @doc """
  `{:ok, attrs}` to merge into the new row (empty when off), or
  `{:error, :isolation_unavailable}` (logged, operator told).
  """
  def attrs do
    if enabled?(), do: isolated(), else: {:ok, %{}}
  end

  defp isolated do
    with {:image, {date, _t}} <- {:image, Druzhok.HostUpdates.newest_root_image(roots_dir())},
         :ok <- Druzhok.Host.sandbox_check(date) do
      {:ok, %{net_isolated: true, root_image: date, runtime: "gvisor"}}
    else
      {:image, _} ->
        refuse("нет образа корня ботов в #{roots_dir()} (sudo ops/build-root)")

      {:error, why} ->
        refuse("образ не прошёл проверку (druzhok-ctl root-check): #{why}")
    end
  end

  defp refuse(why) do
    text = "Новый бот не создан: изоляция включена (NEW_BOT_ISOLATION), но #{why}."
    Logger.error("[create] #{text}")
    alert(text)
    {:error, :isolation_unavailable}
  end

  defp alert(text) do
    now = System.system_time(:second)
    last = :persistent_term.get({__MODULE__, :alerted_at}, nil)

    if last == nil or now - last >= @alert_every_s do
      :persistent_term.put({__MODULE__, :alerted_at}, now)
      Druzhok.DiskCheck.tell_operator(text)
    end
  end

  @doc false
  def reset_alert, do: :persistent_term.erase({__MODULE__, :alerted_at})
end
