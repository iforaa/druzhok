defmodule Druzhok.Repo.Migrations.AddRootImage do
  use Ecto.Migration

  # Each bot on its own minimal root (gVisor phase 2, `Druzhok.BotRoot`).
  # `root_image` is the operator's choice, an image date `YYYYMMDD` built by
  # ops/build-root (`ops/druzhok set`, stored only: it reaches the bot at its
  # next start), nil = the host's root; `started_root_image` is what the
  # running bot was started on, written by the lifecycle controller.
  def change do
    alter table(:instances) do
      add(:root_image, :string)
      add(:started_root_image, :string)
    end
  end
end
