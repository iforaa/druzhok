defmodule Druzhok.Music.Job do
  @moduledoc """
  A song a bot asked for (`music_jobs`, voice-music spec `docs/superpowers/specs/2026-11-30-voice-music-design.md` «Music»):

      awaiting_owner ─pay→ submitting ─gateway id→ pending ─→ done | failed
            │                  └─ refused / unknown ─→ failed
            ├─replace→ superseded
            ├─cancel→ cancelled
            └─30 min→ expired

  `awaiting_owner`, `submitting` and `pending` are unfinished: at most one per
  bot (a partial unique index), which is the bot's lock. `request` is the
  normalized body sent to the gateway; `quoted_kopecks` the price the owner
  confirms, sent as `max_kopecks`. `reference_file_id`: a song from the owner's
  recording (`Druzhok.Music.Recordings`); the file is fetched, converted and
  uploaded again at each submit, never stored.

  `pay_sent_at` and the `note_*` fields: the pay message sent after the bot's
  reply, and the bot's own news about the song (`Druzhok.Music.Notes`).
  """

  use Ecto.Schema

  @unfinished ~w(awaiting_owner submitting pending)

  def unfinished, do: @unfinished

  schema "music_jobs" do
    belongs_to(:instance, Druzhok.Instance)
    field(:status, :string)
    field(:token, :string)
    field(:request, :map)
    field(:quoted_kopecks, :integer)
    field(:model, :string)
    field(:format, :string)
    field(:caption, :string)
    field(:reference_unique_id, :string)
    field(:same_recording, :boolean, default: false)
    field(:same_lyrics, :boolean, default: false)
    field(:pay_chat_id, :integer)
    field(:pay_message_id, :integer)
    field(:superseded_by_id, :integer)
    field(:reference_file_id, :string)
    field(:reference_message_id, :integer)
    field(:gateway_job_id, :string)
    field(:submitted_at, :utc_datetime_usec)
    # Set just before the paid submit goes out; nil while a reference is prepared.
    field(:sent_at, :utc_datetime_usec)
    field(:error, :string)
    field(:finished_at, :utc_datetime_usec)
    # When the «Оплатить» message was claimed for sending (nil: not yet; it
    # goes after the bot's reply or from the 20 s fallback).
    field(:pay_sent_at, :utc_datetime_usec)
    # The latest news for the bot (`Druzhok.Music.Notes`): paid, refused,
    # delivered, failed or not_sent; `note_detail` the reason and what was
    # charged. Offered until `note_acked_seq` reaches `note_seq`.
    field(:note_kind, :string)
    field(:note_detail, :map)
    field(:note_seq, :integer, default: 0)
    field(:note_acked_seq, :integer, default: 0)
    field(:note_offered_at, :utc_datetime_usec)
    field(:note_at, :utc_datetime_usec)
    timestamps(type: :utc_datetime_usec)
  end
end
