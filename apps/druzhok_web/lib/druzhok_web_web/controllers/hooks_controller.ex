defmodule DruzhokWebWeb.HooksController do
  @moduledoc """
  What the bot's `host-events` plugin calls, under its tenant key (`:llm_api`;
  spec `docs/superpowers/specs/2026-12-02-music-pay-flow-design.md` §2, §3). Telegram ids are strings on the wire.

    * `POST /hooks/turn-complete {"chat_id"}`: a turn of the bot ended. In its
      owner's private chat, the pay messages of songs it just asked for go now,
      below its reply (`Druzhok.Music.turn_complete/2`, in the background). 204.
    * `GET /hooks/events?wait=25`: the bot's song notes, held up to 25 s until
      one is written (`Druzhok.Music.Notes.wait/2`); while its relay is paused,
      `{"events": [], "retry_after": 30}` at once.
    * `POST /hooks/events/ack {"ids"}`: notes the bot has reacted to. 204.

  None of them enters `Druzhok.Inflight` (a 25 s poll must not hold queue
  mode's drain or keep the bot awake), writes a usage row or wakes a bot.
  """

  use DruzhokWebWeb, :controller

  alias Druzhok.Music
  alias Druzhok.Music.Notes

  def turn_complete(conn, params) do
    inst = conn.assigns.instance

    case params["chat_id"] do
      chat_id when is_binary(chat_id) -> Music.in_background(fn -> Music.turn_complete(inst, chat_id) end)
      _ -> :ok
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

  defp wait_s(nil), do: 0

  defp wait_s(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp wait_s(_), do: 0
end
