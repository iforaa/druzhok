defmodule Druzhok.Repo.Migrations.AddMusicPayFlow do
  use Ecto.Migration

  # `pay_sent_at`: when the «Оплатить» message was claimed for sending. The
  # bot's tool only stores the row; the message goes after the bot's reply
  # (`POST /hooks/turn-complete`) or from the poller's 20 s fallback, whichever
  # claims it first. Every row from before was sent at once.
  #
  # `note_*`: the latest news about the song for the bot itself (paid,
  # refused, delivered, failed, not_sent), offered by `GET /hooks/events`
  # until the bot acks it. A newer note replaces an older one and bumps
  # `note_seq`; `note_acked_seq` is what the bot has acked.
  def change do
    alter table(:music_jobs) do
      add(:pay_sent_at, :utc_datetime_usec)
      add(:note_kind, :string)
      add(:note_detail, :map)
      add(:note_seq, :integer, null: false, default: 0)
      add(:note_acked_seq, :integer, null: false, default: 0)
      add(:note_offered_at, :utc_datetime_usec)
      add(:note_at, :utc_datetime_usec)
    end

    execute("UPDATE music_jobs SET pay_sent_at = inserted_at", "")
  end
end
