defmodule Druzhok.CpuBoost do
  @moduledoc """
  More CPU while a bot starts (wake-speed step 5): a start runs at its unit's
  `CPUQuota=100%` the whole way to READY, throttled 2-3 s of every wake.

  One operator switch, Settings `start_cpu_boost`: `on` for every gvisor bot, a
  comma-separated list of bot names for those only, anything else (unset
  included) off. On, the bot's env file carries `BOT_START_CPU_BOOST` (the
  percent of the unit's quota), and `druzhok-ctl create` writes the drop-in
  `cpu-boost.conf`: `cpu-boost` raises the quota in the unit's own cgroup before
  the sandbox starts, unless another bot is starting, and `cpu-restore` puts it
  back after READY. Off, the drop-in goes. A change reaches a bot at its next
  start (the env file is written at every start); nothing restarts a bot for it.
  Native bots never get it (their `+` helpers cannot see druzhok-ctl).
  """

  alias Druzhok.{BotSandbox, Settings}

  @key "start_cpu_boost"
  @percent "200"

  @doc "Whether `instance`'s next start runs with more CPU until READY."
  def on?(instance) do
    BotSandbox.gvisor?(instance) and enabled?(Settings.get(@key), Map.get(instance, :name))
  end

  @doc "The env var druzhok-ctl reads, or none."
  def env(instance), do: if(on?(instance), do: %{"BOT_START_CPU_BOOST" => @percent}, else: %{})

  @doc "Whether a `start_cpu_boost` value turns it on for the bot `name`: `on`, or a list naming it."
  def enabled?(value, name) when is_binary(value) do
    case String.trim(value) do
      "on" ->
        true

      list ->
        is_binary(name) and
          name in (list |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")))
    end
  end

  def enabled?(_value, _name), do: false
end
