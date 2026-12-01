defmodule Druzhok.Music.Job do
  @moduledoc """
  A song a bot asked for (`music_jobs`, voice-music spec `docs/superpowers/specs/2026-11-30-voice-music-design.md` «Music»):

      awaiting_owner ─pay→ submitting ─gateway id→ pending ─→ done | failed
            │                  └─ refused / unknown ─→ failed
            ├─cancel→ cancelled
            └─30 min→ expired

  `awaiting_owner`, `submitting` and `pending` are unfinished: at most one per
  bot (a partial unique index), which is the bot's lock. `request` is the
  normalized body sent to the gateway; `quoted_kopecks` the price the owner
  confirms, sent as `max_kopecks`. `reference_file_id`: a song from the owner's
  recording (`Druzhok.Music.Recordings`); the file is fetched, converted and
  uploaded again at each submit, never stored.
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
    field(:reference_file_id, :string)
    field(:reference_message_id, :integer)
    field(:gateway_job_id, :string)
    field(:submitted_at, :utc_datetime_usec)
    # Set just before the paid submit goes out; nil while a reference is prepared.
    field(:sent_at, :utc_datetime_usec)
    field(:error, :string)
    field(:finished_at, :utc_datetime_usec)
    timestamps(type: :utc_datetime_usec)
  end
end
