defmodule Druzhok.Repo.Migrations.MusicReorders do
  use Ecto.Migration

  def change do
    alter table(:music_jobs) do
      add(:reference_unique_id, :string)
      add(:same_recording, :boolean, null: false, default: false)
      add(:same_lyrics, :boolean, null: false, default: false)
      add(:pay_chat_id, :integer)
      add(:pay_message_id, :integer)
      add(:superseded_by_id, :integer)
    end
  end
end
