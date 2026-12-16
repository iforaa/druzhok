defmodule DruzhokWebWeb.TelegramWebhookController do
  @moduledoc """
  Telegram's webhook for webhook-mode bots: `POST /telegram/webhook/:bot`.

  Checks the per-bot secret Telegram echoes in
  `X-Telegram-Bot-Api-Secret-Token`, stores the update and answers 200 at
  once; `Druzhok.Telegram.Relay` hands it to the bot. The 200 goes out only
  after the row is committed, so an update is either queued here or still
  held (and retried) by Telegram. The exception is what `Druzhok.GroupChats`
  refuses: an unapproved group or one past its rate limits gets the 200 with
  nothing stored, and the owner's first /start of a new bot, which
  `Druzhok.Greeting` answers with the welcome instead. The owner's reply to
  that welcome is stored with a note about it in front. An owner's private voice or audio that was queued is also
  kept for a song «по записи» (`Druzhok.Music.Recordings`).
  """

  use DruzhokWebWeb, :controller
  require Logger
  alias Druzhok.{GroupChats, Instance, Repo}
  alias Druzhok.Telegram.{Addressed, Inbox, Relay, Webhook}

  def receive(conn, %{"bot" => name}) do
    with %Instance{} = instance <- Repo.get_by(Instance, name: name),
         true <- Webhook.webhook?(instance) do
      if secret_ok?(conn, instance) do
        store(conn, instance)
      else
        send_resp(conn, 401, "")
      end
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  defp secret_ok?(conn, %Instance{telegram_webhook_secret: secret})
       when is_binary(secret) and secret != "" do
    case get_req_header(conn, "x-telegram-bot-api-secret-token") do
      [given] -> Plug.Crypto.secure_compare(given, secret)
      _ -> false
    end
  end

  defp secret_ok?(_conn, _instance), do: false

  # The cabinet's menu button cannot be set before the owner has opened the
  # bot; their first private message is the moment it can (Druzhok.Cabinet).
  defp retry_cabinet_button(instance, update) do
    if Druzhok.Cabinet.button_moment?(instance, update), do: Druzhok.Cabinet.sync(instance.id)
  end

  defp store(conn, instance) do
    case conn.body_params do
      %{"update_id" => update_id} = update when is_integer(update_id) ->
        case GroupChats.gate(instance, update_id, update) do
          :pass -> greet(conn, instance, update_id, update)
          :drop -> send_resp(conn, 200, "")
        end

      _ ->
        send_resp(conn, 400, "")
    end
  rescue
    error ->
      Logger.error(
        "[telegram webhook] #{instance.name}: could not queue update: #{Exception.message(error)}"
      )

      send_resp(conn, 500, "")
  end

  # A new bot's first message (Druzhok.Greeting): the owner's first /start is
  # answered by the welcome and stored nowhere; their reply to it carries a note.
  defp greet(conn, instance, update_id, update) do
    case Druzhok.Greeting.on_owner_update(instance, update) do
      :drop ->
        retry_cabinet_button(instance, update)
        send_resp(conn, 200, "")

      {:store, update} ->
        enqueue(conn, instance, update_id, update, fn -> :ok end)

      {:store, noted, :reply_noted} ->
        enqueue(conn, instance, update_id, noted, fn -> Druzhok.Greeting.reply_stored(instance) end)
    end
  end

  defp enqueue(conn, instance, update_id, update, stored) do
    wakes = Addressed.wakes?(instance, update)

    case Inbox.enqueue(instance.id, update_id, Jason.encode!(update), wakes: wakes) do
      :ok ->
        stored.()
        Relay.notify(instance.id)
        # Queue mode: a sleeping bot's wake waits for the scheduler's next
        # look at the line; bring it forward (a no-op outside queue mode).
        if wakes and instance.sleeping, do: Druzhok.Lifecycle.Scheduler.hurry()
        retry_cabinet_button(instance, update)
        Druzhok.Music.Recordings.note(instance, update)
        send_resp(conn, 200, "")

      # Switched to polling since the lookup above: Telegram keeps the
      # update and the polling bot fetches it itself.
      {:error, :not_webhook} ->
        send_resp(conn, 404, "")
    end
  end
end
