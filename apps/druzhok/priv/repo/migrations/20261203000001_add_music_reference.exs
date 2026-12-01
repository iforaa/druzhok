defmodule Druzhok.Repo.Migrations.AddMusicReference do
  use Ecto.Migration

  # A song from the owner's recording (Mureka reference): the recording's
  # Telegram file id, downloaded again at every submit, and its message id,
  # which the «Оплатить» message replies to.
  def change do
    alter table(:music_jobs) do
      add(:reference_file_id, :string)
      add(:reference_message_id, :integer)
    end
  end
end
