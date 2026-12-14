defmodule DruzhokWebWeb.PanelController do
  @moduledoc """
  The bot panel's API (spec `docs/superpowers/specs/2026-10-24-bot-panel-design.md`;
  the writes: `2026-10-26-panel-controls-design.md`, `2026-10-31-panel-editable-pages-design.md`). `Plugs.Edge` and
  `Plugs.PanelAuth` have run: `conn.assigns.instance` is the owner's bot.

      GET /app/api/bot
      GET /app/api/files
      GET /app/api/files/:kind            soul | memory | user
      GET /app/api/jobs
      GET /app/api/skills
      GET /app/api/skills/:name
      GET /app/api/skills/:category/:name
      GET /app/api/site
      GET /app/api/site/published
      GET /app/api/invites
      GET /app/api/image-models
      GET /app/api/voice-models      ruoc's speech models and the default pair
      GET /app/api/music/:token      a song awaiting the owner (or its outcome)
      POST /app/api/music/:token/pay     starts it (init data under 10 min old)
      POST /app/api/music/:token/cancel  (init data under 10 min old)
      POST /app/api/files/:kind              {"text": "...", "base_sha256": "..." | null}
      POST /app/api/skills/:name             same body (init data under 1 hour old)
      POST /app/api/skills/:category/:name   same body
      POST /app/api/settings        {"changes": {"language": "en", ...}}
      POST /app/api/delete          deletes the bot (init data under 10 min old)
      GET /app/api/groups
      POST /app/api/groups/:chat_id {"action": "approve" | "block" | "remove"} (init data under 10 min old)
      POST /app/api/group-privacy   {"on": true | false} reads every group message or only calls (init data under 10 min old)
      GET /app/api/storage?path=<folder below workspace>   what takes the bot's space (C1)
      POST /app/api/storage/delete  {"path"} a workspace entry (init data under 10 min old), then C1 of its folder
      POST /app/api/storage/send    {"path"} a file ≤ 16 MB to the owner's chat through the bot
      POST /app/api/new-chat        the bot sends the owner a tappable /new (one per bot per 10 s); 204
  """

  use DruzhokWebWeb, :controller

  require Logger

  alias Druzhok.Panel
  alias DruzhokWebWeb.Plugs.PanelAuth

  def bot(conn, _params), do: reply(conn, Panel.bot(conn.assigns.instance))
  def files(conn, _params), do: reply(conn, Panel.files(conn.assigns.instance))
  def file(conn, %{"kind" => kind}), do: content(conn, Panel.file(conn.assigns.instance, kind))
  def jobs(conn, _params),
    do: reply(conn, Panel.jobs(conn.assigns.instance, owner: conn.assigns[:panel_owner]))

  def skills(conn, _params) do
    groups = Panel.skills(conn.assigns.instance)
    reply(conn, %{skills: groups.own, system: groups.system})
  end

  def skill(conn, %{"category" => cat, "name" => name}),
    do: content(conn, Panel.skill(conn.assigns.instance, [cat, name]))

  def skill(conn, %{"name" => name}),
    do: content(conn, Panel.skill(conn.assigns.instance, [name]))

  def site(conn, _params) do
    files =
      case Panel.site(conn.assigns.instance) do
        nil -> nil
        list -> Enum.map(list, &Map.take(&1, [:site, :path, :size, :type]))
      end

    reply(conn, %{files: files})
  end

  # Separate from `site`: the settings screen shows the address on every open,
  # and that needs no directory listing as the bot's uid. `published` is null
  # when the gateway did not answer.
  def published(conn, _params),
    do: reply(conn, %{published: Panel.published(conn.assigns.instance)})

  def invites(conn, _params) do
    case Panel.invites(conn.assigns.instance) do
      {:ok, body} -> reply(conn, body)
      :error -> PanelAuth.error(conn, 502, "invites_unavailable", "could not load the invites")
    end
  end

  def image_models(conn, _params) do
    case Panel.image_models() do
      {:ok, models} ->
        reply(conn, %{models: models})

      :error ->
        PanelAuth.error(conn, 502, "catalogue_unavailable", "could not load the picture models")
    end
  end

  def voice_models(conn, _params) do
    case Panel.voice_models() do
      {:ok, body} -> reply(conn, body)
      :error -> PanelAuth.error(conn, 502, "catalogue_unavailable", "could not load the voices")
    end
  end

  # A song is the bot's request; only the owner's own tap pays for it
  # (Druzhok.Music). PanelAuth has checked the init data's signature and that
  # its user owns this bot; the row must be this bot's too.
  def music(conn, %{"token" => token}) do
    case Druzhok.Music.view(conn.assigns.instance, token) do
      {:ok, view} -> reply(conn, view)
      :not_found -> PanelAuth.error(conn, 404, "not_found", "no such song")
    end
  end

  # Spends money: a replayed init data must not be good for it for 24 hours.
  @music_max_age_s 600

  def music_pay(conn, %{"token" => token}), do: music_decide(conn, &Druzhok.Music.pay/2, token)
  def music_cancel(conn, %{"token" => token}), do: music_decide(conn, &Druzhok.Music.cancel/2, token)

  defp music_decide(conn, decide, token) do
    if System.system_time(:second) - conn.assigns.auth_date > @music_max_age_s do
      PanelAuth.error(conn, 401, "init_stale", "close the panel and open it again")
    else
      case decide.(conn.assigns.instance, token) do
        {:ok, view} -> reply(conn, view)
        {:error, status, type, message} -> PanelAuth.error(conn, status, type, message)
      end
    end
  end

  # These files instruct the bot, so a replayed init data should not be good
  # for 24 hours, but delete's 10 minutes would throw away someone's typing.
  @save_max_age_s 3600

  def save_file(conn, %{"kind" => kind} = params), do: save(conn, {:file, kind}, params)

  def save_skill(conn, %{"category" => cat, "name" => name} = params),
    do: save(conn, {:skill, [cat, name]}, params)

  def save_skill(conn, %{"name" => name} = params), do: save(conn, {:skill, [name]}, params)

  defp save(conn, target, params) do
    if System.system_time(:second) - conn.assigns.auth_date > @save_max_age_s do
      PanelAuth.error(conn, 401, "init_stale", "close the panel and open it again")
    else
      case Panel.Editor.save(
             conn.assigns.instance,
             target,
             params["text"],
             params["base_sha256"]
           ) do
        {:ok, saved} ->
          reply(conn, saved)

        {:error, status, type, message, extra} ->
          PanelAuth.error(conn, status, type, message, extra)
      end
    end
  end

  def settings(conn, %{"changes" => changes}) when is_map(changes) do
    case Druzhok.Panel.Settings.save(conn.assigns.instance, changes) do
      {:ok, inst} -> reply(conn, %{bot: Panel.bot(inst)})
      {:error, status, type, message} -> PanelAuth.error(conn, status, type, message)
    end
  end

  def settings(conn, _params),
    do: PanelAuth.error(conn, 400, "invalid_setting", "the body must be {\"changes\": {...}}")

  # A delete is the one write a replayed init data could do lasting harm with,
  # so it takes a panel opened in the last 10 minutes rather than 24 hours.
  @delete_max_age_s 600

  def delete(conn, _params) do
    if System.system_time(:second) - conn.assigns.auth_date > @delete_max_age_s do
      PanelAuth.error(conn, 401, "init_stale", "close the panel and open it again")
    else
      :ok = Druzhok.BotManager.delete(conn.assigns.instance.name)
      reply(conn, %{deleted: true})
    end
  end

  # --- Файлы (bot storage spec D2.3) ---------------------------------------

  def storage(conn, params) do
    with {:ok, segs} <- path(conn, params) do
      storage_reply(conn, Panel.Storage.view(conn.assigns.instance, segs))
    end
  end

  # Deletes for good, like «Удалить бота»: a panel opened in the last 10 minutes.
  def storage_delete(conn, params) do
    if System.system_time(:second) - conn.assigns.auth_date > @delete_max_age_s do
      PanelAuth.error(conn, 401, "init_stale", "close the panel and open it again")
    else
      with {:ok, segs} <- path(conn, params) do
        storage_reply(conn, Panel.Storage.delete(conn.assigns.instance, segs))
      end
    end
  end

  def storage_send(conn, params) do
    with {:ok, segs} <- path(conn, params) do
      case Panel.Storage.send(conn.assigns.instance, segs) do
        :ok -> reply(conn, %{sent: true})
        other -> storage_reply(conn, other)
      end
    end
  end

  defp path(conn, params) do
    case Panel.Storage.segments(params["path"]) do
      {:ok, segs} -> {:ok, segs}
      :error -> PanelAuth.error(conn, 400, "bad_path", "no such path")
    end
  end

  defp storage_reply(conn, {:ok, c1}), do: reply(conn, c1)
  defp storage_reply(conn, :not_found), do: PanelAuth.error(conn, 404, "not_found", "nothing there")

  defp storage_reply(conn, {:error, :refused_root}),
    do: PanelAuth.error(conn, 403, "refused", "the files folder itself is not deleted")

  defp storage_reply(conn, {:error, :refused_sites}),
    do: PanelAuth.error(conn, 403, "refused", "site files are the bot's: ask the bot")

  defp storage_reply(conn, {:error, :refused_link}),
    do: PanelAuth.error(conn, 403, "refused", "a link is not deleted here")

  defp storage_reply(conn, {:error, :too_large}),
    do: PanelAuth.error(conn, 413, "too_large", "over 16 MB")

  defp storage_reply(conn, {:error, :no_owner}),
    do: PanelAuth.error(conn, 409, "no_owner", "the bot has no owner chat")

  defp storage_reply(conn, {:error, :telegram}),
    do: PanelAuth.error(conn, 502, "telegram_failed", "Telegram did not take the file")

  defp storage_reply(conn, {:error, reason}) do
    Logger.warning("[panel] #{conn.assigns.instance.name}: storage: #{inspect(reason) |> String.slice(0, 200)}")
    PanelAuth.error(conn, 503, "unavailable", "try again later")
  end

  # --- «Новый разговор» ---------------------------------------------------

  @new_chat_every_s 10
  # Held while the send runs: longer than `Panel.new_chat/1`'s 30 s bound, so a
  # slow send cannot let a second one through.
  @new_chat_inflight_s 60

  def new_chat(conn, _params) do
    inst = conn.assigns.instance
    key = {:new_chat, inst.id}

    case DruzhokWebWeb.Panel.Limiter.take(key, @new_chat_inflight_s) do
      {:ok, ref} ->
        case Panel.new_chat(inst) do
          :ok ->
            # The 10 s count from the message that went out.
            DruzhokWebWeb.Panel.Limiter.hold(key, ref, @new_chat_every_s)
            send_resp(conn, 204, "")

          {:error, reason} ->
            # Not sent: the owner may try again at once.
            DruzhokWebWeb.Panel.Limiter.forget(key, ref)

            if reason == :no_owner,
              do: PanelAuth.error(conn, 409, "no_owner", "the bot has no owner chat"),
              else:
                PanelAuth.error(conn, 502, "telegram_failed", "Telegram did not take the message")
        end

      :busy ->
        # Its own type: the panel's per-IP limit is also a 429, and that one sent nothing.
        PanelAuth.error(conn, 429, "new_chat_recent", "sent a moment ago or still sending")
    end
  end

  def groups(conn, _params),
    do: reply(conn, %{groups: Druzhok.GroupChats.list(conn.assigns.instance)})

  # Who may talk to the bot, and approving restarts it: a replayed init data should
  # not be good for that for 24 hours.
  @group_max_age_s 600

  def group(conn, %{"chat_id" => chat_id} = params) do
    if System.system_time(:second) - conn.assigns.auth_date > @group_max_age_s do
      PanelAuth.error(conn, 401, "init_stale", "close the panel and open it again")
    else
      with {:ok, id} <- chat_id(chat_id),
           {:ok, inst} <- Druzhok.GroupChats.decide(conn.assigns.instance, id, params["action"]) do
        reply(conn, %{groups: Druzhok.GroupChats.list(inst), bot: Panel.bot(inst)})
      else
        {:error, :not_found} -> PanelAuth.error(conn, 404, "not_found", "no such group")
        {:error, :polling} -> PanelAuth.error(conn, 409, "groups_polling", "this bot cannot work in groups")
        {:error, :invalid_action} -> PanelAuth.error(conn, 400, "invalid_setting", "unknown action")
      end
    end
  end

  # Whether the bot gets every message of its groups (`Telegram.GroupPrivacy`).
  # Telegram holds it, so this answers with the getMe that confirmed the change;
  # on a 502 the page reads the bot again.
  def group_privacy(conn, %{"on" => on}) when is_boolean(on) do
    inst = conn.assigns.instance

    if System.system_time(:second) - conn.assigns.auth_date > @group_max_age_s do
      PanelAuth.error(conn, 401, "init_stale", "close the panel and open it again")
    else
      case Druzhok.Telegram.GroupPrivacy.set(inst.telegram_token, on) do
        {:ok, _on, me} ->
          Panel.remember_profile(inst.telegram_token, me)
          reply(conn, %{bot: Panel.bot(inst)})

        {:error, reason} ->
          # setMySettings may have gone through: the panel reads getMe afresh.
          Panel.forget_profile(inst.telegram_token)
          Logger.warning("[panel] group privacy for #{inst.name} not confirmed: #{inspect(reason)}")
          PanelAuth.error(conn, 502, "telegram_failed", "Telegram did not confirm the setting")
      end
    end
  end

  def group_privacy(conn, _params),
    do: PanelAuth.error(conn, 400, "invalid_setting", "the body must be {\"on\": true | false}")

  # Telegram's chat ids fit in 52 bits; anything longer is not one.
  defp chat_id(text) do
    if Regex.match?(~r/^-?\d{1,18}$/, text),
      do: {:ok, String.to_integer(text)},
      else: {:error, :not_found}
  end

  defp content(conn, {:ok, body}), do: reply(conn, body)
  defp content(conn, :not_found), do: PanelAuth.error(conn, 404, "not_found", "no such file")

  defp content(conn, :not_text),
    do: PanelAuth.error(conn, 422, "not_text", "the file is not text")

  # Group changes in the cabinet also return its full bot card (billing, access).
  defp reply(%{assigns: %{account_id: _}} = conn, %{bot: _} = body),
    do: reply(conn, Map.delete(body, :bot))

  defp reply(conn, body) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> json(body)
  end
end
