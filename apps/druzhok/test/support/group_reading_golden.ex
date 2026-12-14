defmodule Druzhok.GroupReadingGolden do
  @moduledoc """
  What group reading must leave untouched when it is off: the env, config.yaml's
  telegram extra, the prompt, the help text and the wake decisions, for a few
  bots. `outputs/0` computes them; `test/fixtures/group_reading_off.json` holds
  what `origin/main` (8964ab3, before the switch) computed with this same module,
  and `GroupReadingTest` compares the two. Since then it is rewritten only for a
  deliberate prompt or help change (the Telegram polls line): rebuild it with the
  same command from the branch making that change, with group reading off, and
  check that its diff holds that change and nothing else.

  To regenerate, in a checkout of 8964ab3 (test DB migrated):
  `MIX_ENV=test mix run -e 'Code.require_file("<this file>"); File.write!("<fixture>",
  Jason.encode_to_iodata!(Druzhok.GroupReadingGolden.outputs(), pretty: true))'`.
  """

  alias Druzhok.Instance
  alias Druzhok.Runtime.Hermes
  alias Druzhok.Runtime.Hermes.Voice

  @token "111:GOLDEN"
  @username "golden_bot"
  @bot_id 111

  def token, do: @token
  def username, do: @username

  def instances do
    base = %Instance{
      name: "golden-a",
      telegram_token: @token,
      tenant_key: "dk-golden",
      model: "x",
      owner_telegram_id: 42,
      allowed_telegram_ids: Jason.encode!(["100"]),
      telegram_mode: "polling",
      memory_provider: "mnemosyne",
      timezone: "UTC"
    }

    %{
      "all_pictures_ru" => %{
        base
        | mention_only: false,
          allowed_telegram_chats: Jason.encode!(["-1001"]),
          image_gen_enabled: true,
          group_images_enabled: true,
          language: "ru"
      },
      "mention_trigger_en" => %{
        base
        | name: "golden-b",
          mention_only: true,
          trigger_name: "Клео",
          image_gen_enabled: false,
          group_images_enabled: true,
          language: "en"
      },
      "pictures_no_groups_ru" => %{
        base
        | name: "golden-c",
          mention_only: true,
          image_gen_enabled: true,
          group_images_enabled: false,
          language: "ru"
      }
    }
  end

  @doc "Every output by instance key, plus the wake table: JSON-ready."
  def outputs do
    Application.put_env(:druzhok, :test_usernames, %{@token => @username})
    Druzhok.Telegram.Addressed.username(%{telegram_token: @token})
    wait_username(50)

    per =
      for {key, inst} <- instances(), into: %{} do
        {key,
         %{
           "env" => Hermes.env_vars(inst),
           "rules" => Voice.product_rules(inst),
           "help" => Druzhok.Cleohub.help_text(inst),
           "telegram_extra" => telegram_extra(inst)
         }}
      end

    Map.put(per, "wakes", wakes())
  end

  defp wait_username(0), do: :ok

  defp wait_username(n) do
    if Druzhok.Telegram.Addressed.username(%{telegram_token: @token}) == @username,
      do: :ok,
      else: (Process.sleep(10) && wait_username(n - 1))
  end

  # The `platforms.telegram.extra` block sync_config writes into an empty config.
  defp telegram_extra(inst) do
    dir = Path.join(System.tmp_dir!(), "golden-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "workspace"))

    try do
      File.write!(Path.join(dir, "config.yaml"), "model:\n  default: \"x\"\n")
      :ok = Hermes.sync_config(Map.put(inst, :operator_telegram_id, 4242), dir)
      content = File.read!(Path.join(dir, "config.yaml"))
      [_, block] = String.split(content, "platforms:\n", parts: 2)
      String.replace("platforms:\n" <> block, dir, "<dir>")
    after
      File.rm_rf!(dir)
    end
  end

  @doc "`[[instance, update, wakes?]]` for every instance and update in `updates/0`."
  def wakes do
    for {ikey, inst} <- Enum.sort(instances()), {ukey, update} <- Enum.sort(updates()) do
      [ikey, ukey, Druzhok.Telegram.Addressed.wakes?(inst, update)]
    end
  end

  def updates do
    group = %{"id" => -1001, "type" => "supergroup", "title" => "g"}
    other = %{"id" => -2002, "type" => "group", "title" => "h"}
    me = %{"id" => 5, "first_name" => "P"}

    msg = fn chat, fields ->
      %{"message" => Map.merge(%{"message_id" => 1, "chat" => chat, "from" => me}, fields)}
    end

    %{
      "plain" => msg.(other, %{"text" => "я перевёл"}),
      "plain_free_chat" => msg.(group, %{"text" => "я перевёл"}),
      "mention" =>
        msg.(other, %{
          "text" => "@#{@username} кто сдал?",
          "entities" => [%{"type" => "mention", "offset" => 0, "length" => 11}]
        }),
      "trigger" => msg.(other, %{"text" => "Клео, кто сдал?"}),
      "reply" =>
        msg.(other, %{"text" => "а ты?", "reply_to_message" => %{"from" => %{"id" => @bot_id}}}),
      "command" =>
        msg.(other, %{
          "text" => "/new",
          "entities" => [%{"type" => "bot_command", "offset" => 0, "length" => 4}]
        }),
      "command_to_me" =>
        msg.(other, %{
          "text" => "/new@#{@username}",
          "entities" => [%{"type" => "bot_command", "offset" => 0, "length" => 15}]
        }),
      "command_reply" =>
        msg.(other, %{
          "text" => "/stop",
          "entities" => [%{"type" => "bot_command", "offset" => 0, "length" => 5}],
          "reply_to_message" => %{"from" => %{"id" => @bot_id}}
        }),
      "other_bot" =>
        msg.(other, %{
          "text" => "@other_bot привет",
          "entities" => [%{"type" => "mention", "offset" => 0, "length" => 10}]
        }),
      "photo" => msg.(other, %{"photo" => [%{"file_id" => "f"}]}),
      "dm" => msg.(%{"id" => 5, "type" => "private"}, %{"text" => "привет"}),
      "callback" => %{"callback_query" => %{"id" => "c", "data" => "x"}},
      "member" => %{"my_chat_member" => %{"chat" => other}}
    }
  end
end
