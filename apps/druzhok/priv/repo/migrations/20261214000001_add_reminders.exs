defmodule Druzhok.Repo.Migrations.AddReminders do
  use Ecto.Migration

  # Plain reminders sent by druzhok without waking the bot (scale-bots step 3,
  # `Druzhok.Reminders`). `instances.reminders_enabled`: the per-bot switch,
  # off everywhere. `reminders`: one row per reminder; `next_at` is the next
  # due time, `due_at` the occurrence being sent (kept across retries),
  # `claimed_at` the poller's lease. Text is the owner's: never logged.
  def change do
    alter table(:instances) do
      add(:reminders_enabled, :boolean, null: false, default: false)
    end

    create table(:reminders) do
      add(:instance_id, references(:instances, on_delete: :delete_all), null: false)
      add(:chat_id, :integer, null: false)
      add(:thread_id, :string)
      add(:text, :text, null: false)
      add(:kind, :string, null: false)
      add(:schedule, :string, null: false)
      add(:timezone, :string, null: false)
      add(:next_at, :utc_datetime_usec, null: false)
      add(:due_at, :utc_datetime_usec)
      add(:tries, :integer, null: false, default: 0)
      add(:fail_streak, :integer, null: false, default: 0)
      add(:times_left, :integer)
      add(:state, :string, null: false, default: "active")
      add(:sent_count, :integer, null: false, default: 0)
      add(:last_sent_at, :utc_datetime_usec)
      add(:last_error, :string)
      add(:claimed_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    # The poller's due query, and a bot's own list (active count, history).
    create(index(:reminders, [:state, :next_at]))
    create(index(:reminders, [:instance_id, :state]))
  end
end
