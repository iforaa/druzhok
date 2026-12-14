defmodule Druzhok.GroupReading do
  @moduledoc """
  Group reading (spec `group-reading`, PR 2): in an approved group the bot sees
  every message as context, answers only when addressed, and has the same tools,
  memory and files as in its owner's chat.

  One operator switch, Settings `group_reading` (`ops/druzhok settings set
  group_reading=…`): `on` for every bot, a comma-separated list of bot names for
  those only, anything else (unset included) off. Off is the behaviour from before
  the switch, exactly; every rule that differs asks `on?/1` or `running?/1`.

  Hermes reads its env only at start, so an awake bot is judged by the mode it
  was started with (`instances.started_group_reading`, written by the lifecycle
  controller from the env of each start as soon as it is built, so a start in
  progress is judged by the mode it starts in), and an asleep or stopped one by
  the live setting, the mode it will start in (`running?/1`). A change reaches
  the bots through `apply_change/2`.
  """

  import Ecto.Query
  alias Druzhok.{Instance, Repo, Settings}
  alias Druzhok.Telegram.Inbox

  @key "group_reading"

  @doc """
  Whether `instance` builds its env, config and prompt with group reading on: the
  live setting. `BotManager.prepare_start/1` reads it once per start and keeps it
  on the struct (`:group_reading_now`), so env and config cannot disagree.
  """
  def on?(instance) do
    case Map.get(instance, :group_reading_now) do
      v when is_boolean(v) -> v
      _ -> enabled?(Settings.get(@key), Map.get(instance, :name))
    end
  end

  @doc "`instance` with the live mode read once, for one start's env and config."
  def resolve(instance), do: Map.put(instance, :group_reading_now, on?(instance))

  @doc """
  The mode wakes and group rate limits follow: what the awake bot was started
  with (or is starting with), else the live mode it will start in.
  """
  def running?(instance) do
    if awake?(instance),
      do: Map.get(instance, :started_group_reading) == true,
      else: on?(instance)
  end

  # Active and not asleep. Between a wake's `sleeping: false` and its env being
  # built the flag is still the last start's: the window is one controller step.
  defp awake?(instance) do
    Map.get(instance, :active) == true and Map.get(instance, :sleeping) != true and
      Map.get(instance, :delete_requested) != true
  end

  @doc "Whether a `group_reading` value turns it on for the bot `name`."
  def enabled?(value, name) do
    case names(value) do
      :all -> true
      list -> is_binary(name) and name in list
    end
  end

  @doc """
  What a `group_reading` value names: `:all` for exactly `on` (spaces around it
  allowed), else the bot names of a comma-separated list, blanks left out
  (`on,` is a list naming a bot called `on`).
  """
  def names(value) when is_binary(value) do
    case String.trim(value) do
      "on" -> :all
      list -> list |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end
  end

  def names(_value), do: []

  @doc "What an env built for a start says about its mode (`Runtime.Hermes`)."
  def started?(env), do: env["HERMES_GROUP_LIMITS"] == "off"

  @doc """
  Brings the bots to a new `group_reading` value, `old` being the value before
  it. For every bot not being deleted:

    * mode differs from `started_group_reading`, or from the old value (a start
      already under way read that one): `settings_seq` is bumped, so the
      lifecycle controller quiet-restarts an awake bot into it (an asleep one
      takes it at its wake);
    * mode went on → off (by the setting, or it runs on): its pending chatter
      (`wakes: false` rows other than votes, `Inbox.drop_chatter/2`) is dropped
      as `"mode_switch"`. With
      `TELEGRAM_REQUIRE_MENTION=false` an off-mode bot would answer every one of
      them, up to a week of chatter, outside the group rate limits.

  Returns `%{restart: [name], dropped: %{name => rows}}`.
  """
  def apply_change(old, new) do
    bots =
      from(i in Instance, where: i.delete_requested == false, order_by: i.name) |> Repo.all()

    Enum.reduce(bots, %{restart: [], dropped: %{}}, fn inst, acc ->
      now_on = enabled?(new, inst.name)
      was_on = enabled?(old, inst.name) or inst.started_group_reading

      acc =
        if now_on != inst.started_group_reading or now_on != enabled?(old, inst.name) do
          bump_settings(inst.id)
          %{acc | restart: acc.restart ++ [inst.name]}
        else
          acc
        end

      with true <- was_on and not now_on,
           n when n > 0 <- Inbox.drop_chatter(inst.id, "mode_switch") do
        %{acc | dropped: Map.put(acc.dropped, inst.name, n)}
      else
        _ -> acc
      end
    end)
  end

  # As `GroupChats` does for an approval: the controller restarts an awake bot at
  # a quiet moment, and any start applies it.
  defp bump_settings(instance_id) do
    from(i in Instance, where: i.id == ^instance_id)
    |> Repo.update_all(inc: [settings_seq: 1], set: [settings_saved_at: DateTime.utc_now()])
  end
end
