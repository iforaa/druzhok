defmodule Druzhok.Reminders.Gate do
  @moduledoc """
  Whether a reminder may be a plain text druzhok sends (scale-bots step 3 spec §4).
  It only ever refuses: every outcome but a classifier answer of exactly
  `200 {"verdict": "fixed"}` is a refusal, and the bot then makes a Hermes
  cron job instead, which is today's behaviour.

    1. Caps, in code points (`String.codepoints/1`, the gateway's unit): `text`
       1-1000, `user_request` 1-4000 and not blank, `turn_text` at most 8000.
    2. Deterministic pre-checks: a URL in `text`, or a request word stem
       (`@stems`, case-insensitive, `ё` read as `е`) in `text`,
       `user_request` or `turn_text`.
    3. ruoc-gateway's `POST /partner/classify/reminder` (`Druzhok.Ruoc.classify_reminder/2`)
       with druzhok's partner token, the whole call bounded at 5 s.

  The texts are the owner's: nothing here logs them; callers log the
  outcome (`describe/1`) and `p_fixed` only.
  """

  require Logger

  @max_text 1000
  @max_request 4000
  @max_turn 8000
  @timeout_ms 5_000

  # Words of a request that needs work at send time. Substrings, so a stem
  # matches its forms («погод» → «погода», «погоду»). A false hit only sends
  # the reminder to cronjob, as today.
  @stems ~w(
    провер проверь найди найти узна узнай посчита посчитай подсчит собери собрать сравни
    отчет сводк курс погод новост прогноз поищи посмотри
    check find collect report summar weather news price forecast search track
  ) ++ ["look up", "look it up"]

  @doc "The stems the pre-check refuses on."
  def stems, do: @stems

  @type fields :: %{text: String.t(), user_request: String.t(), turn_text: String.t()}

  @doc """
  The caps and pre-checks, no call: `:ok` or `{:error, reason}`, reason one of
  `:text_empty`, `:text_too_long`, `:request_empty`, `:request_too_long`,
  `:turn_too_long`, `:url`, `{:stem, field}`.
  """
  def precheck(%{text: text, user_request: req, turn_text: turn}) do
    cond do
      String.trim(text) == "" -> {:error, :text_empty}
      count(text) > @max_text -> {:error, :text_too_long}
      String.trim(req) == "" -> {:error, :request_empty}
      count(req) > @max_request -> {:error, :request_too_long}
      count(turn) > @max_turn -> {:error, :turn_too_long}
      url?(text) -> {:error, :url}
      stem?(text) -> {:error, {:stem, :text}}
      stem?(req) -> {:error, {:stem, :user_request}}
      stem?(turn) -> {:error, {:stem, :turn_text}}
      true -> :ok
    end
  end

  @doc """
  The whole gate: `{:ok, p_fixed}` only for the gateway's `200` with
  `verdict == "fixed"`; otherwise `{:error, reason}` (`precheck/1`'s, or
  `{:task, p_fixed}`, `{:http, status}`, `:timeout`, `{:transport, reason}`,
  `:bad_reply`).

  Options: `:timeout_ms` (default 5000, also `config :druzhok,
  :reminder_gate_timeout_ms`), `:classify` (a `fn body, timeout_ms ->` in
  place of `Druzhok.Ruoc.classify_reminder/2`, for tests).
  """
  def check(fields, opts \\ []) do
    with :ok <- precheck(fields), do: classify(fields, opts)
  end

  @doc "The classifier call alone (no pre-check), with `check/2`'s results and options."
  def classify(%{text: text, user_request: req, turn_text: turn}, opts \\ []) do
    timeout = min(Keyword.get(opts, :timeout_ms, default_timeout()), default_timeout())
    fun = Keyword.get(opts, :classify, &Druzhok.Ruoc.classify_reminder/2)
    body = %{user_request: req, turn_text: turn, text: text}

    task = Task.Supervisor.async_nolink(Druzhok.Reminders.TaskSup, fn -> fun.(body, timeout) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, reply} -> verdict(reply)
      {:exit, _} -> {:error, :bad_reply}
      nil -> {:error, :timeout}
    end
  end

  defp default_timeout, do: Application.get_env(:druzhok, :reminder_gate_timeout_ms, @timeout_ms)

  defp verdict({:ok, 200, %{"verdict" => "fixed"} = body}), do: {:ok, p_fixed(body)}
  defp verdict({:ok, 200, %{"verdict" => "task"} = body}), do: {:error, {:task, p_fixed(body)}}
  defp verdict({:ok, 200, _}), do: {:error, :bad_reply}
  defp verdict({:ok, status, _}) when is_integer(status), do: {:error, {:http, status}}
  defp verdict({:error, {:transport, %{reason: :timeout}}}), do: {:error, :timeout}
  defp verdict({:error, {:transport, reason}}), do: {:error, {:transport, reason}}
  # No partner token here (Ruoc's require_token).
  defp verdict({:error, why}) when is_binary(why), do: {:error, :not_configured}
  defp verdict(_), do: {:error, :bad_reply}

  defp p_fixed(%{"p_fixed" => p}) when is_number(p), do: p
  defp p_fixed(_), do: nil

  @doc "A reason for the log: no customer text, only the class."
  def describe({:stem, field}), do: "stem_in_#{field}"
  def describe({:task, p}), do: "task p_fixed=#{inspect(p)}"
  def describe({:http, status}), do: "http_#{status}"
  def describe({:transport, reason}), do: "transport #{inspect(reason) |> String.slice(0, 80)}"
  def describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  def describe(other), do: inspect(other) |> String.slice(0, 80)

  defp count(s), do: s |> String.codepoints() |> length()

  defp url?(text), do: Regex.match?(~r{(?:https?://|www\.|t\.me/)}iu, text)

  defp stem?(s) do
    folded = s |> String.downcase() |> String.replace("ё", "е")
    Enum.any?(@stems, &String.contains?(folded, &1))
  end
end
