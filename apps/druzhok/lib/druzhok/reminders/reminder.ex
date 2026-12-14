defmodule Druzhok.Reminders.Reminder do
  @moduledoc """
  A plain reminder (`reminders`, scale-bots step 3 spec §5): a fixed text druzhok
  sends to the owner's private chat at `next_at`, with the bot's token.

      active ─sent, last time→ done
        ├─cancel→ canceled
        └─refused for good (one-shot; recurring at 3 in a row), 24 h late, 5 tries→ failed

  `kind` is `once` (`schedule` = the ISO time in the bot's zone) or `every`
  (`daily HH:MM`, `weekdays HH:MM`, `weekly <day> HH:MM`, `every N hours`).
  `due_at` is the occurrence being sent, set at claim and kept while a retry
  moves `next_at`; `tries` counts attempts at it; `fail_streak` occurrences in
  a row Telegram refused. `times_left` nil = no limit; `times_left + sent_count`
  is the `times` asked for. `claimed_at` is the poller's 2-minute lease and
  `claim_token` the claim's own token: every mark is conditional on it.
  """

  use Ecto.Schema

  @states ~w(active done canceled failed)
  def states, do: @states

  schema "reminders" do
    belongs_to(:instance, Druzhok.Instance)
    field(:chat_id, :integer)
    field(:thread_id, :string)
    field(:text, :string)
    field(:kind, :string)
    field(:schedule, :string)
    field(:timezone, :string)
    field(:next_at, :utc_datetime_usec)
    field(:due_at, :utc_datetime_usec)
    field(:tries, :integer, default: 0)
    field(:fail_streak, :integer, default: 0)
    field(:times_left, :integer)
    field(:state, :string, default: "active")
    field(:sent_count, :integer, default: 0)
    field(:last_sent_at, :utc_datetime_usec)
    field(:last_error, :string)
    field(:claimed_at, :utc_datetime_usec)
    field(:claim_token, :string)
    timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
  end
end
