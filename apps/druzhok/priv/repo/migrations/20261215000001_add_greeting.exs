defmodule Druzhok.Repo.Migrations.AddGreeting do
  use Ecto.Migration

  # A new bot's first message (spec 2026-12-14-bot-first-message-design.md,
  # Druzhok.Greeting). The column default "skipped" covers every existing row
  # and any row a previous release inserts later; only BotManager.insert/3
  # writes "new", so only bots it creates are greeted.
  # Reversible: rolled back, the columns go, and adding them again gives every
  # row "skipped". A code-only rollback keeps them: then run by hand
  #   UPDATE instances SET greeting_state = 'skipped' WHERE greeting_state IN ('new', 'sending');
  # or a later redeploy's poller could greet a bot whose owner wrote meanwhile
  # (the previous release never records it).
  def change do
    alter table(:instances) do
      add(:greeting_state, :string, default: "skipped")
      add(:greeting_start_at, :utc_datetime_usec)
      add(:greeting_owner_spoke_at, :utc_datetime_usec)
      add(:greeting_claimed_at, :utc_datetime_usec)
      add(:greeted_at, :utc_datetime_usec)
      add(:greeting_reply_pending, :boolean, null: false, default: false)
    end
  end
end
