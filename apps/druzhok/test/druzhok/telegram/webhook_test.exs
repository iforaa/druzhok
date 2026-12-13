defmodule Druzhok.Telegram.WebhookTest do
  use ExUnit.Case, async: false

  import Druzhok.BotFixtures
  alias Druzhok.{Instance, Repo}
  alias Druzhok.Telegram.{Inbox, Webhook}

  setup do
    tg = Bypass.open()
    Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{tg.port}")
    on_exit(fn -> Application.delete_env(:druzhok, :telegram_api_base) end)
    Bypass.stub(tg, "POST", "/:bot/setWebhook", fn conn ->
      Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":true}))
    end)
    %{tg: tg}
  end

  test "registers the same URL, secret and all update types as Hermes", %{tg: tg} do
    inst = relay_instance(%{telegram_token: "TOK"})
    Bypass.expect_once(tg, "POST", "/:bot/setWebhook", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      params = Jason.decode!(raw)
      assert params["url"] == Webhook.public_url(inst)
      assert params["secret_token"] == Repo.get!(Instance, inst.id).telegram_webhook_secret
      assert Enum.sort(params["allowed_updates"]) == Enum.sort(~w(message edited_message channel_post edited_channel_post inline_query chosen_inline_result callback_query shipping_query pre_checkout_query poll poll_answer my_chat_member chat_member chat_join_request chat_boost removed_chat_boost message_reaction message_reaction_count business_connection business_message edited_business_message deleted_business_messages purchased_paid_media managed_bot guest_message))
      refute Map.has_key?(params, "drop_pending_updates")
      Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":true}))
    end)
    assert {:ok, inst, 0} = Webhook.set_mode(inst.name, "webhook")
    assert :ok = Webhook.register_created(inst)
  end

  test "Telegram registration failure keeps the created mode and secret", %{tg: tg} do
    inst = relay_instance(%{telegram_token: "TOK"})
    Bypass.expect_once(tg, "POST", "/:bot/setWebhook", fn conn -> Plug.Conn.resp(conn, 500, "down") end)
    assert {:ok, %{telegram_mode: "webhook", telegram_webhook_secret: secret}, 0} = Webhook.set_mode(inst.name, "webhook")
    assert :ok = Webhook.register_created(Repo.get!(Instance, inst.id))
    assert is_binary(secret)
  end

  test "set_mode on an existing polling bot does not register before restart", %{tg: tg} do
    parent = self()
    Bypass.stub(tg, "POST", "/:bot/setWebhook", fn conn ->
      send(parent, :registered)
      Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":true}))
    end)
    inst = relay_instance(%{telegram_token: "TOK", telegram_mode: "polling"})
    assert {:ok, %{telegram_mode: "webhook"}, 0} = Webhook.set_mode(inst.name, "webhook")
    refute_received :registered
  end

  test "port is 20000 + id up to 999; past it only for a start in its own netns" do
    assert Webhook.port(%{id: 9}) == 20_009
    assert Webhook.port(%{id: 999}) == 20_999
    assert Webhook.port(%{id: 1000}) == nil
    assert Webhook.port(%{id: nil}) == nil
    # The running bot's old netns is not enough: the next start must have one.
    assert Webhook.port(%{id: 1009, net_isolated: false, started_net_isolated: true}) == nil

    Druzhok.HostStub.use()
    assert Webhook.port(%{id: 1009, net_isolated: true}) == nil
    Druzhok.HostStub.set_net_isolation(true)
    assert Webhook.port(%{id: 1009, net_isolated: true}) == 20_009
    assert Webhook.port(%{id: 12_345, net_isolated: true}) == 20_345
    assert Webhook.port(%{id: 1009, net_isolated: false, started_net_isolated: true}) == nil
    assert Webhook.port(%{id: 65_535, net_isolated: true}) == nil
  end

  test "the relay's port past 999 needs a bot started in its own netns" do
    assert Webhook.running_port(%{id: 9}) == 20_009
    assert Webhook.running_port(%{id: 1009, net_isolated: true}) == nil
    assert Webhook.running_port(%{id: 1009, net_isolated: true, started_net_isolated: false}) == nil
    assert Webhook.running_port(%{id: 1009, started_net_isolated: true}) == 20_009
    assert Webhook.running_port(%{id: 65_535, started_net_isolated: true}) == nil
  end

  test "a bot numbered over 999 may not leave its own netns" do
    big = %Instance{id: 1500, name: "big", model: "m", workspace: "/tmp/x", net_isolated: true}
    small = %{big | id: 15}

    refute Instance.changeset(big, %{net_isolated: false}).valid?
    assert Instance.changeset(small, %{net_isolated: false}).valid?
    assert Instance.changeset(big, %{display_name: "x"}).valid?
  end

  test "the public URL is the bot's path on PHX_HOST" do
    prev = System.get_env("PHX_HOST")
    System.put_env("PHX_HOST", "druzhok.example.org")

    on_exit(fn ->
      if prev, do: System.put_env("PHX_HOST", prev), else: System.delete_env("PHX_HOST")
    end)

    assert Webhook.public_url(%{name: "kot"}) ==
             "https://druzhok.example.org/telegram/webhook/kot"
  end

  test "BOT_WEBHOOK_HOST, when set, is the webhook's host; the panel's stays PHX_HOST" do
    prev = {System.get_env("PHX_HOST"), System.get_env("BOT_WEBHOOK_HOST")}
    System.put_env("PHX_HOST", "druzhok.example.org")
    System.put_env("BOT_WEBHOOK_HOST", "hooks.example.org")

    on_exit(fn ->
      for {k, v} <- Enum.zip(["PHX_HOST", "BOT_WEBHOOK_HOST"], Tuple.to_list(prev)),
          do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    assert Webhook.public_url(%{name: "kot"}) == "https://hooks.example.org/telegram/webhook/kot"
    assert Webhook.public_host?()

    System.put_env("BOT_WEBHOOK_HOST", "")
    assert Webhook.public_url(%{name: "kot"}) == "https://druzhok.example.org/telegram/webhook/kot"
  end

  describe "set_mode/3" do
    test "webhook generates the secret once and keeps it" do
      inst = relay_instance()

      assert {:ok, %{telegram_mode: "webhook", telegram_webhook_secret: secret}, 0} =
               Webhook.set_mode(inst.name, "webhook")

      assert secret =~ ~r/^[0-9a-f]{64}$/
      assert {:ok, _, 0} = Webhook.set_mode(inst.name, "polling")

      assert {:ok, %{telegram_webhook_secret: ^secret}, 0} =
               Webhook.set_mode(inst.name, "webhook")
    end

    test "refuses an id outside the port range" do
      inst =
        Repo.insert!(%Instance{
          id: 1_000_000 + System.unique_integer([:positive]),
          name: "relaybig#{System.unique_integer([:positive])}",
          model: "m",
          workspace: "/tmp/x/workspace"
        })

      on_exit(fn -> Repo.delete(inst) end)
      assert inst.id > 999
      assert {:error, {:id_out_of_range, _}} = Webhook.set_mode(inst.name, "webhook")
    end

    test "leaving webhook mode with queued updates needs force, which drops them" do
      inst = relay_instance(%{telegram_mode: "webhook", telegram_webhook_secret: "s"})
      :ok = Inbox.enqueue(inst.id, 1, ~s({"update_id":1}))
      :ok = Inbox.enqueue(inst.id, 2, ~s({"update_id":2}))

      assert {:error, {:pending, 2}} = Webhook.set_mode(inst.name, "polling")
      assert Repo.get!(Instance, inst.id).telegram_mode == "webhook"

      assert {:ok, %{telegram_mode: "polling"}, 2} =
               Webhook.set_mode(inst.name, "polling", force: true)

      assert Inbox.pending_count(inst.id) == 0
    end

    test "once switched to polling, the endpoint can no longer queue for the bot" do
      inst = relay_instance(%{telegram_mode: "webhook", telegram_webhook_secret: "s"})
      assert {:ok, %{telegram_mode: "polling"}, 0} = Webhook.set_mode(inst.name, "polling")
      assert {:error, :not_webhook} = Inbox.enqueue(inst.id, 1, "{}")
    end

    test "unknown bot" do
      assert {:error, :not_found} = Webhook.set_mode("no-such-bot", "webhook")
    end
  end

  describe "pause/3 and resume/1" do
    test "a pause holds until its time, resume clears it" do
      inst = relay_instance()
      refute Webhook.paused(Repo.get!(Instance, inst.id))

      :ok = Webhook.pause(inst.id, :stopping)
      assert {"stopping", until} = Webhook.paused(Repo.get!(Instance, inst.id))
      assert DateTime.diff(until, DateTime.utc_now()) in 290..300

      :ok = Webhook.resume(inst.id)
      refute Webhook.paused(Repo.get!(Instance, inst.id))
    end

    test "a pause whose time has passed no longer holds" do
      inst = relay_instance()
      :ok = Webhook.pause(inst.id, :rejected_config, -1)
      refute Webhook.paused(Repo.get!(Instance, inst.id))
    end
  end
end
