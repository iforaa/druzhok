defmodule Druzhok.Repo.Migrations.AddRuntime do
  use Ecto.Migration

  # Each bot in its own gVisor sandbox (gVisor phase 3, `Druzhok.BotSandbox`).
  # `runtime` is the operator's choice, `native` (the default, as every bot
  # ran before) or `gvisor` (`ops/druzhok set`, stored only: it reaches the
  # bot at its next start); `started_runtime` is what the running bot was
  # started with, written by the lifecycle controller.
  def change do
    alter table(:instances) do
      add(:runtime, :string, null: false, default: "native")
      add(:started_runtime, :string)
    end
  end
end
