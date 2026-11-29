defmodule Druzhok.Repo.Migrations.AddNetIsolated do
  use Ecto.Migration

  # A private network for each bot (gVisor phase 1, `Druzhok.BotNet`).
  # `net_isolated` is the operator's switch (`ops/druzhok set`, stored only: it
  # reaches the bot at its next start); `started_net_isolated` is what the
  # running bot was started with, written by the lifecycle controller.
  def change do
    alter table(:instances) do
      add(:net_isolated, :boolean, null: false, default: false)
      add(:started_net_isolated, :boolean, null: false, default: false)
    end
  end
end
