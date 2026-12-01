defmodule Druzhok.Repo.Migrations.AddMusicReference do
  use Ecto.Migration

  # A song from the owner's recording (Mureka reference): the recording's
  # Telegram file id, downloaded again at every submit, and its message id,
  # which the «Оплатить» message replies to. `sent_at`: when the paid submit
  # left (a row without it was never sent: a restart while the recording was
  # being prepared charged nothing).
  def change do
    alter table(:music_jobs) do
      add(:reference_file_id, :string)
      add(:reference_message_id, :integer)
      add(:sent_at, :utc_datetime_usec)
    end

    # A row submitting across the deploy was sent by the old code, which sent at once.
    execute("UPDATE music_jobs SET sent_at = submitted_at WHERE status = 'submitting'", "")
  end
end
