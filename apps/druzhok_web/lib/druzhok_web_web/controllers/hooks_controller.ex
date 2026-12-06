defmodule DruzhokWebWeb.HooksController do
  @moduledoc """
  What the bot's `host-events` plugin calls, under its tenant key (`:llm_api`;
  pay-flow spec §2, §3). Telegram ids are strings on the wire.

    * `POST /hooks/turn-complete {"chat_id"}`: a turn of the bot ended. In its
      owner's private chat, the pay messages of songs it just asked for go now,
      below its reply (`Druzhok.Music.turn_complete/2`, in the background); and
      its disk is checked from a live reading (`Druzhok.DiskCheck.check_soon/1`,
      at most once a minute per bot). 204.
    * `GET /hooks/events?wait=25`: the bot's song notes, held up to 25 s until
      one is written (`Druzhok.Music.Notes.wait/2`); while its relay is paused,
      `{"events": [], "retry_after": 30}` at once.
    * `POST /hooks/events/ack {"ids"}`: notes the bot has reacted to. 204.
    * `POST /hooks/storage/reserve {"bytes"}`: space for an incoming file before
      hermes downloads it (`Druzhok.StorageReservations`, bot storage spec C2):
      `{"ok": true, "id", "used_kb", "limit_kb"}` or `{"ok": false, "used_kb",
      "limit_kb"}`; `limit_kb` is the shown limit, null for none; 503 when the
      live reading failed (hermes then allows).
    * `POST /hooks/storage/release {"id"}`: the download is over. 204.

  None of them enters `Druzhok.Inflight` (a 25 s poll must not hold queue
  mode's drain or keep the bot awake), writes a usage row or wakes a bot.
  """

  use DruzhokWebWeb, :controller
  require Logger

  alias Druzhok.Music
  alias Druzhok.Music.Notes

  def turn_complete(conn, params) do
    inst = conn.assigns.instance
    Druzhok.DiskCheck.check_soon(inst.name)

    # A string on the wire; a number is taken too, so a plugin that sends one
    # still gets the button below the reply.
    case params["chat_id"] do
      chat_id when is_binary(chat_id) or is_integer(chat_id) ->
        Music.in_background(fn -> Music.turn_complete(inst, to_string(chat_id)) end)

      other ->
        Logger.warning("[hooks] #{inst.name} turn-complete without a chat id: #{inspect(other) |> String.slice(0, 60)}")
    end

    send_resp(conn, 204, "")
  end

  def events(conn, params) do
    case Notes.wait(conn.assigns.instance, wait_s(params["wait"])) do
      {:ok, events} -> json(conn, %{events: events})
      {:paused, retry_after} -> json(conn, %{events: [], retry_after: retry_after})
    end
  end

  def ack(conn, params) do
    case params["ids"] do
      ids when is_list(ids) -> Notes.ack(conn.assigns.instance, ids)
      _ -> :ok
    end

    send_resp(conn, 204, "")
  end

  def storage_reserve(conn, params) do
    inst = conn.assigns.instance

    case params["bytes"] do
      bytes when is_integer(bytes) and bytes >= 0 ->
        case Druzhok.StorageReservations.reserve(inst, bytes) do
          {:ok, id, used, limit} ->
            json(conn, %{ok: true, id: id, used_kb: used, limit_kb: limit})

          {:refused, used, limit} ->
            json(conn, %{ok: false, used_kb: used, limit_kb: limit})

          {:error, _reason} ->
            conn |> put_status(503) |> json(%{error: "unavailable"})
        end

      _ ->
        conn |> put_status(400) |> json(%{error: "bytes must be a non-negative integer"})
    end
  end

  def storage_release(conn, params) do
    case params["id"] do
      id when is_binary(id) -> Druzhok.StorageReservations.release(conn.assigns.instance, id)
      _ -> :ok
    end

    send_resp(conn, 204, "")
  end

  defp wait_s(nil), do: 0

  defp wait_s(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp wait_s(_), do: 0
end
