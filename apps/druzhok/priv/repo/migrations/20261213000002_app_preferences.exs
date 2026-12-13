defmodule Druzhok.Repo.Migrations.AppPreferences do
  use Ecto.Migration

  def change do
    alter table(:instances) do
      add(:app_consent, :boolean, null: false, default: true)
      add(:app_voice_replies, :boolean, null: false, default: false)
    end
  end
end
