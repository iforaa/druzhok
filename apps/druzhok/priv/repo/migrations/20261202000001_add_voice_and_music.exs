defmodule Druzhok.Repo.Migrations.AddVoiceAndMusic do
  use Ecto.Migration

  # Voice answers and music through ruoc-gateway (spec docs/superpowers/specs/2026-11-30-voice-music-design.md). `tts_model`
  # and `tts_voice`: the owner's voice, nil = the default. `music_jobs`: a song a
  # bot asked for, from the owner's confirmation to delivery; an unfinished row
  # (awaiting_owner, submitting, pending) is the bot's lock, one at a time.
  def change do
    alter table(:instances) do
      add(:tts_model, :string)
      add(:tts_voice, :string)
    end

    create table(:music_jobs) do
      add(:instance_id, references(:instances, on_delete: :delete_all), null: false)
      add(:status, :string, null: false)
      add(:token, :string, null: false)
      add(:request, :map, null: false)
      add(:quoted_kopecks, :integer, null: false)
      add(:model, :string, null: false)
      add(:format, :string)
      add(:caption, :string)
      add(:gateway_job_id, :string)
      add(:submitted_at, :utc_datetime_usec)
      add(:error, :string)
      add(:finished_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:music_jobs, [:token]))
    create(index(:music_jobs, [:status]))
    create(index(:music_jobs, [:instance_id, :submitted_at]))

    create(
      unique_index(:music_jobs, [:instance_id],
        name: :music_jobs_one_unfinished,
        where: "status IN ('awaiting_owner', 'submitting', 'pending')"
      )
    )
  end
end
