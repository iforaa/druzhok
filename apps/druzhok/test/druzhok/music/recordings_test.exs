defmodule Druzhok.Music.RecordingsTest do
  @moduledoc "The owner's last recordings, for a song «по записи» (mureka-refs §5)."
  use ExUnit.Case, async: false

  alias Druzhok.Music.Recordings

  @owner 42

  setup do
    inst = %{id: System.unique_integer([:positive]), owner_telegram_id: @owner}
    on_exit(fn -> Application.delete_env(:druzhok, :music_recording_ttl_s); Recordings.clear(inst.id) end)
    %{inst: inst}
  end

  defp update(id, media, opts \\ []) do
    from = Keyword.get(opts, :from, @owner)
    chat = Keyword.get(opts, :chat, %{"id" => from, "type" => "private"})
    %{"update_id" => 1000 + id, "message" => Map.merge(%{"message_id" => id, "from" => %{"id" => from}, "chat" => chat}, media)}
  end

  defp voice(id), do: %{"voice" => %{"file_id" => "v#{id}", "mime_type" => "audio/ogg", "duration" => 9, "file_size" => 9000}}

  defp ids(inst), do: inst.id |> Recordings.list() |> Enum.map(& &1.message_id)

  test "keeps the owner's private voice, audio and audio document", %{inst: inst} do
    Recordings.note(inst, update(1, voice(1)))
    Recordings.note(inst, update(2, %{"audio" => %{"file_id" => "a2", "mime_type" => "audio/mpeg", "duration" => 40}}))
    Recordings.note(inst, update(3, %{"document" => %{"file_id" => "d3", "mime_type" => "audio/x-m4a", "file_size" => 5}}))

    assert [%{file_id: "d3", kind: "document", mime: "audio/x-m4a", size: 5},
            %{file_id: "a2", kind: "audio", duration: 40},
            %{file_id: "v1", kind: "voice", duration: 9, size: 9000}] = Recordings.list(inst.id)

    assert Recordings.get(inst.id, 1).file_id == "d3"
    assert Recordings.get(inst.id, 3).file_id == "v1"
    assert Recordings.get(inst.id, 4) == nil
  end

  test "ignores others' messages, groups, non-audio documents, text and edits", %{inst: inst} do
    Recordings.note(inst, update(1, voice(1), from: 7))
    Recordings.note(inst, update(2, voice(2), chat: %{"id" => -100, "type" => "group"}))
    Recordings.note(inst, update(3, %{"document" => %{"file_id" => "x", "mime_type" => "application/pdf"}}))
    Recordings.note(inst, update(4, %{"text" => "привет"}))
    Recordings.note(inst, %{"update_id" => 5, "edited_message" => update(5, voice(5))["message"]})
    Recordings.note(%{id: inst.id, owner_telegram_id: nil}, update(6, voice(6)))
    assert ids(inst) == []
  end

  test "the last 3 by message_id; an older or repeated one changes nothing", %{inst: inst} do
    for id <- [1, 2, 3, 4], do: Recordings.note(inst, update(id, voice(id)))
    assert ids(inst) == [4, 3, 2]

    # Telegram retried an old delivery, and one out of order.
    Recordings.note(inst, update(1, voice(1)))
    Recordings.note(inst, update(3, %{"voice" => %{"file_id" => "other"}}))
    assert ids(inst) == [4, 3, 2]
    assert Recordings.get(inst.id, 2).file_id == "v3"

    Recordings.note(inst, update(6, voice(6)))
    Recordings.note(inst, update(5, voice(5)))
    assert ids(inst) == [6, 5, 4]
  end

  test "kept 2 hours: an expired one is gone and its redelivery does not revive it", %{inst: inst} do
    Recordings.note(inst, update(1, voice(1)))
    Application.put_env(:druzhok, :music_recording_ttl_s, 0)
    assert Recordings.get(inst.id, 1) == nil
    # A redelivery carrying other media: were it taken, the file id would change.
    Recordings.note(inst, update(1, voice(9)))
    Application.delete_env(:druzhok, :music_recording_ttl_s)
    assert [%{message_id: 1, file_id: "v1"}] = Recordings.list(inst.id)
  end

  test "bots are kept apart", %{inst: inst} do
    other = %{inst | id: inst.id + 1_000_000}
    Recordings.note(inst, update(1, voice(1)))
    assert Recordings.list(other.id) == []
  end
end
