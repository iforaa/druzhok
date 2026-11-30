defmodule Druzhok.SpeechTest do
  # async: false: pair/2 reads Settings rows.
  use ExUnit.Case, async: false

  alias Druzhok.{Instance, RuocStub, Settings, Speech}

  @models RuocStub.audio_models()
  @catalog {:ok, @models}

  setup do
    on_exit(fn ->
      for k <- ~w(tts_default_model tts_default_voice), do: Settings.set(k, "")
    end)

    :ok
  end

  defp pair(attrs, catalog \\ @catalog), do: Speech.pair(struct(Instance, attrs), catalog)

  describe "pair/2" do
    test "the bot's own listed pair" do
      assert {:ok, %{model: "ruoc-tts-plain", voice: "vera", entry: %{"id" => "ruoc-tts-plain"}}} =
               pair(%{tts_model: "ruoc-tts-plain", tts_voice: "vera"})
    end

    test "a voice of another model falls to the next step" do
      assert {:ok, %{model: "ruoc-tts-fast", voice: "alice"}} = pair(%{tts_model: "ruoc-tts-plain", tts_voice: "alice"})
    end

    test "Settings' defaults, then the catalogue's first with its default voice" do
      Settings.set("tts_default_model", "ruoc-tts-fast")
      Settings.set("tts_default_voice", "boris")
      assert {:ok, %{model: "ruoc-tts-fast", voice: "boris"}} = pair(%{})

      Settings.set("tts_default_voice", "")
      assert {:ok, %{model: "ruoc-tts-fast", voice: "alice"}} = pair(%{})

      Settings.set("tts_default_model", "gone")
      assert {:ok, %{model: "ruoc-tts-fast", voice: "alice"}} = pair(%{})
    end

    test "a voiceless first entry is skipped for one that has a voice" do
      voiceless = %{"id" => "mute", "operation" => "speech"}
      assert {:ok, %{model: "ruoc-tts-fast", voice: "alice"}} = pair(%{}, {:ok, [voiceless | @models]})
      assert :none == pair(%{}, {:ok, [voiceless]})
    end

    test "no speech model listed: none" do
      assert :none == pair(%{}, {:ok, RuocStub.audio_models() |> Enum.filter(&(&1["operation"] == "music"))})
    end

    test "no catalogue: the stored pair as it is, the bot's before Settings'" do
      Settings.set("tts_default_model", "m2")
      Settings.set("tts_default_voice", "v2")
      assert {:ok, %{model: "m1", voice: "v1", entry: nil}} = pair(%{tts_model: "m1", tts_voice: "v1"}, {:error, "down"})
      assert {:ok, %{model: "m2", voice: "v2", entry: nil}} = pair(%{tts_model: "m1"}, {:error, "down"})
    end

    test "no catalogue and nothing whole stored: none" do
      assert :none == pair(%{tts_model: "m1"}, {:error, "down"})
    end
  end

  describe "valid_pair?/3" do
    test "nil/nil, a model alone, a model and one of its voices" do
      assert Speech.valid_pair?(nil, nil, @models)
      assert Speech.valid_pair?("ruoc-tts-fast", nil, @models)
      assert Speech.valid_pair?("ruoc-tts-fast", "boris", @models)
      refute Speech.valid_pair?("ruoc-tts-fast", "vera", @models)
      refute Speech.valid_pair?(nil, "vera", @models)
      refute Speech.valid_pair?("ruoc-mureka", nil, @models)
      refute Speech.valid_pair?("gone", nil, @models)
    end
  end

  describe "pieces/4" do
    @fast Enum.find(@models, &(&1["id"] == "ruoc-tts-fast"))
    @plain Enum.find(@models, &(&1["id"] == "ruoc-tts-plain"))

    test "style and a clamped speed on a model that takes them" do
      assert [%{"text" => "hi", "style" => "calm", "speed" => 0.5}] = Speech.pieces("hi", "calm", 0.1, @fast)
      assert [%{"text" => "hi", "speed" => 1.25}] = Speech.pieces("hi", "", 1.25, @fast)
    end

    test "neither on a model without them, nor without a catalogue" do
      assert [%{"text" => "hi"} = p] = Speech.pieces("hi", "calm", 1.5, @plain)
      assert map_size(p) == 1
      assert [%{"text" => "hi"}] = Speech.pieces("hi", "calm", 1.5, nil)
    end

    test "text and style over max_chars: the style goes; still over: pieces" do
      short = %{"max_chars" => 10, "style" => true}
      assert [%{"text" => "12345678"} = p] = Speech.pieces("12345678", "style", nil, short)
      refute Map.has_key?(p, "style")
      pieces = Speech.pieces("Один два. Три четыре.", "s", nil, short)
      assert Enum.map(pieces, & &1["text"]) == ["Один два.", "Три", "четыре."]
      refute Enum.any?(pieces, &Map.has_key?(&1, "style"))
    end
  end

  describe "split/2" do
    test "whole sentences packed greedily" do
      assert Speech.split("Раз. Два! Три? Четыре…", 10) == ["Раз. Два!", "Три?", "Четыре…"]
    end

    test "a long sentence is cut at words, a long word at code points, nothing over max" do
      text = "Очень длинное предложение без точек которое не помещается " <> String.duplicate("я", 25)
      pieces = Speech.split(text, 20)
      assert Enum.all?(pieces, &(Speech.chars(&1) <= 20))
      assert Enum.join(pieces, " ") |> String.replace(" ", "") == String.replace(text, " ", "")
    end

    test "code points, not graphemes" do
      assert Speech.chars("е́") == 2
    end
  end
end
