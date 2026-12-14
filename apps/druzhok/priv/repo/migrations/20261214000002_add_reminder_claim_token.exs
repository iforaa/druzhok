defmodule Druzhok.Repo.Migrations.AddReminderClaimToken do
  use Ecto.Migration

  # The poller's claim on a reminder (`Druzhok.Reminders`): a random token set
  # with `claimed_at`, so only the pass that holds the claim can mark the row.
  def change do
    alter table(:reminders) do
      add(:claim_token, :string)
    end
  end
end
