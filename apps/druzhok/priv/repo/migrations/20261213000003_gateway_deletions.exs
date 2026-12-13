defmodule Druzhok.Repo.Migrations.GatewayDeletions do
  use Ecto.Migration

  def change do
    # The gateway may retry after the lifecycle controller already destroyed the bot.
    create table(:gateway_deletions, primary_key: false) do
      add(:account_hash, :binary, primary_key: true)
      add(:bot_account_id, :string, null: false)
    end
  end
end
