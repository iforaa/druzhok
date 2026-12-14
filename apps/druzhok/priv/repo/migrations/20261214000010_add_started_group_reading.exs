defmodule Druzhok.Repo.Migrations.AddStartedGroupReading do
  use Ecto.Migration

  # Whether the running bot was started with group reading on (Settings
  # `group_reading`, `Druzhok.GroupReading`): hermes reads its env only at
  # start, so wakes and group rate limits judge a running bot by this, not by
  # the live setting. Written by the lifecycle controller, like started_runtime.
  def change do
    alter table(:instances) do
      add(:started_group_reading, :boolean, null: false, default: false)
    end
  end
end
