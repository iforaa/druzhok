defmodule Druzhok.Speech do
  @moduledoc """
  A bot's voice answers through ruoc-gateway (spec `docs/superpowers/specs/2026-11-30-voice-music-design.md`, «Speech
  proxy»): which model and voice speak, how hermes's OpenAI fields map onto
  the model's, and how a text longer than the model takes is cut.

  The pair, first that the catalogue lists wins: the bot's own
  `tts_model`/`tts_voice` (the owner's choice), Settings
  `tts_default_model`/`tts_default_voice`, the catalogue's first speech entry
  and its `default_voice`. A model without a voice speaks in its
  `default_voice`. With no catalogue at all (cold cache in an outage) the
  stored pair goes through as it is, and nothing model-specific is sent.
  """

  alias Druzhok.{Instance, Ruoc, Settings}

  @doc """
  The pair for `inst` given `catalog` (`Ruoc.audio_models/0`'s answer):
  `{:ok, %{model: id, voice: id, entry: map | nil}}` or `:none` when there is
  nothing to speak with.
  """
  def pair(%Instance{} = inst, catalog) do
    candidates = [
      {inst.tts_model, inst.tts_voice},
      {Settings.get("tts_default_model"), Settings.get("tts_default_voice")}
    ]

    case catalog do
      {:ok, models} ->
        speech = Ruoc.speech_models(models)

        # Else the first speech entry that has a voice to speak in.
        Enum.find_value(candidates, fn {m, v} -> listed(speech, m, v) end) ||
          Enum.find_value(speech, &with_voice(&1, nil)) || :none

      _ ->
        case Enum.find(candidates, fn {m, v} -> present?(m) and present?(v) end) do
          {m, v} -> {:ok, %{model: m, voice: v, entry: nil}}
          nil -> :none
        end
    end
  end

  @doc "The default pair, as `pair/2` resolves it for a bot that chose nothing."
  def default_pair(catalog), do: pair(%Instance{}, catalog)

  defp listed(_speech, m, _v) when m in [nil, ""], do: nil

  defp listed(speech, m, v) do
    case Enum.find(speech, &(&1["id"] == m)) do
      nil ->
        nil

      entry ->
        cond do
          not present?(v) -> with_voice(entry, nil)
          voice?(entry, v) -> with_voice(entry, v)
          true -> nil
        end
    end
  end

  defp with_voice(entry, nil) do
    case entry["default_voice"] || first_voice(entry) do
      v when is_binary(v) and v != "" -> {:ok, %{model: entry["id"], voice: v, entry: entry}}
      _ -> nil
    end
  end

  defp with_voice(entry, v), do: {:ok, %{model: entry["id"], voice: v, entry: entry}}

  defp first_voice(%{"voices" => [%{"id" => id} | _]}), do: id
  defp first_voice(_), do: nil

  defp voice?(entry, v), do: Enum.any?(entry["voices"] || [], &(&1["id"] == v))

  defp present?(v), do: is_binary(v) and v != ""

  @doc """
  Whether `model`/`voice` may be stored as a bot's choice against the speech
  entries of `models`: nil/nil (the default), a speech model with nil (its
  default voice), or a speech model with one of its voices.
  """
  def valid_pair?(nil, nil, _models), do: true
  def valid_pair?(nil, _voice, _models), do: false

  def valid_pair?(model, voice, models) do
    case Enum.find(Ruoc.speech_models(models), &(&1["id"] == model)) do
      nil -> false
      entry -> voice == nil or voice?(entry, voice)
    end
  end

  @doc """
  hermes's request mapped onto the model, as the pieces to speak:
  `[%{"text", "style"?, "speed"?}]`. `instructions` becomes `style` only when
  the model takes one, `speed` only when it has a range (clamped to it). A
  text and style over `max_chars` lose the style; a text still over it is cut
  at sentence boundaries. Without an `entry` (no catalogue) only the text goes.
  """
  def pieces(text, _instructions, _speed, nil), do: [%{"text" => text}]

  def pieces(text, instructions, speed, entry) do
    max = entry["max_chars"]
    style = if entry["style"] == true and present?(instructions), do: instructions
    speed = speed(speed, entry["speed"])

    {texts, style} =
      cond do
        not (is_integer(max) and max > 0) -> {[text], style}
        chars(text) + chars(style || "") <= max -> {[text], style}
        chars(text) <= max -> {[text], nil}
        true -> {split(text, max), nil}
      end

    for t <- texts do
      %{"text" => t}
      |> then(&if(style, do: Map.put(&1, "style", style), else: &1))
      |> then(&if(speed, do: Map.put(&1, "speed", speed), else: &1))
    end
  end

  defp speed(s, %{"min" => lo, "max" => hi}) when is_number(s) and is_number(lo) and is_number(hi),
    do: s |> max(lo) |> min(hi)

  defp speed(_s, _range), do: nil

  @doc "Code points, as the gateway counts a narration."
  def chars(s), do: s |> String.codepoints() |> length()

  @doc """
  `text` cut into pieces of at most `max` code points: whole sentences where
  they fit, then whole words, then hard cuts. Blank pieces are dropped.
  """
  def split(text, max) when is_integer(max) and max > 0 do
    text
    |> String.split(~r/(?<=[.!?…])\s+/u, trim: true)
    |> Enum.flat_map(&fit(&1, max, ~r/\s+/u))
    |> pack(max, " ")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # A sentence too long for one piece is cut at words, a word at code points.
  defp fit(part, max, splitter) do
    cond do
      chars(part) <= max ->
        [part]

      splitter != nil ->
        part |> String.split(splitter, trim: true) |> Enum.flat_map(&fit(&1, max, nil)) |> pack(max, " ")

      true ->
        part |> String.codepoints() |> Enum.chunk_every(max) |> Enum.map(&Enum.join/1)
    end
  end

  # Greedy: as many consecutive parts per piece as fit.
  defp pack(parts, max, sep) do
    {done, current} =
      Enum.reduce(parts, {[], nil}, fn part, {done, cur} ->
        cond do
          cur == nil -> {done, part}
          chars(cur) + chars(sep) + chars(part) <= max -> {done, cur <> sep <> part}
          true -> {[cur | done], part}
        end
      end)

    Enum.reverse(if current, do: [current | done], else: done)
  end
end
