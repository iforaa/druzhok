defmodule DruzhokWebWeb.PanelApiTest do
  use DruzhokWebWeb.ConnCase

  alias Druzhok.{Instance, Repo}
  alias Druzhok.InitDataFixture, as: F

  @edge "edge-secret"
  @token "123:secret"

  setup do
    root = Path.join(System.tmp_dir!(), "panelapi-#{System.unique_integer([:positive])}")
    prev = System.get_env("DRUZHOK_DATA_ROOT")
    System.put_env("DRUZHOK_DATA_ROOT", root)
    Application.put_env(:druzhok, :edge_secret, @edge)
    Application.put_env(:druzhok, :telegram_init_key, F.key())
    Application.put_env(:druzhok, :panel_lister, {Druzhok.FakeFind, :list})

    on_exit(fn ->
      if prev,
        do: System.put_env("DRUZHOK_DATA_ROOT", prev),
        else: System.delete_env("DRUZHOK_DATA_ROOT")

      for k <- [:edge_secret, :telegram_init_key, :panel_lister],
          do: Application.delete_env(:druzhok, k)

      File.rm_rf!(root)
    end)

    n = System.unique_integer([:positive])

    inst =
      Repo.insert!(%Instance{
        name: "panel#{n}",
        model: "m",
        workspace: Path.join([root, "panel#{n}", "workspace"]),
        telegram_token: @token,
        owner_telegram_id: 456,
        active: false
      })

    dir = Path.join(root, inst.name)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SOUL.md"), "# Вася")
    %{inst: inst, dir: dir}
  end

  defp api(conn, path, opts \\ []) do
    init = Keyword.get(opts, :init, F.build(123, @token, Keyword.get(opts, :user, 456)))

    conn
    |> then(
      &if(e = Keyword.get(opts, :edge, @edge),
        do: put_req_header(&1, "x-druzhok-edge", e),
        else: &1
      )
    )
    |> put_req_header("authorization", "tma " <> init)
    |> put_req_header("x-telegram-bot", Keyword.get(opts, :bot, "123"))
    |> put_req_header(
      "x-forwarded-for",
      Keyword.get(opts, :ip, "203.0.113.#{System.unique_integer([:positive]) |> rem(250)}")
    )
    |> then(fn c ->
      case Keyword.fetch(opts, :post) do
        {:ok, body} ->
          c
          |> put_req_header("content-type", "application/json")
          |> post(path, Jason.encode!(body))

        :error ->
          get(c, path)
      end
    end)
  end

  defp error_type(conn), do: Jason.decode!(conn.resp_body)["error"]["type"]

  test "only a fresh owner can issue an app code" do
    path = "/app/api/app-code"
    assert %{"code" => code, "expires_at" => _} = json_response(api(build_conn(), path, post: %{}), 200)
    assert code =~ ~r/^\d{8}$/
    assert api(build_conn(), path, post: %{}, user: 999).status == 403
    old = F.build(123, @token, 456, auth_date: System.system_time(:second) - 660)
    assert api(build_conn(), path, post: %{}, init: old).status == 401
  end

  test "the owner gets the bot view and a Markdown file", %{conn: conn} do
    conn1 = api(conn, "/app/api/bot")
    assert conn1.status == 200
    assert get_resp_header(conn1, "cache-control") == ["no-store"]
    body = Jason.decode!(conn1.resp_body)
    assert body["bot_id"] == 123 and body["state"] == "stopped"
    refute conn1.resp_body =~ @token

    conn2 = api(build_conn(), "/app/api/files/soul")
    assert Jason.decode!(conn2.resp_body)["text"] == "# Вася"

    assert api(build_conn(), "/app/api/files/nope").status == 404
    assert api(build_conn(), "/app/api/files").status == 200
    assert api(build_conn(), "/app/api/jobs").status == 200
    assert api(build_conn(), "/app/api/skills").status == 200
    assert api(build_conn(), "/app/api/site").status == 200
    assert Jason.decode!(api(build_conn(), "/app/api/site/published").resp_body) == %{"published" => []}
    assert api(build_conn(), "/app/api/skills/nope").status == 404

    # No ruoc key: the invites cannot load, and say so.
    conn3 = api(build_conn(), "/app/api/invites")
    assert conn3.status == 502 and error_type(conn3) == "invites_unavailable"
  end

  defp real_asset do
    static = Path.join([Application.app_dir(:druzhok_web, "priv"), "static", "app"])
    html = File.read!(Path.join(static, "index.html"))

    [ref | _] =
      Regex.scan(~r{/app/(assets/[^"]+)}, html, capture: :all_but_first) |> List.flatten()

    "/app/" <> ref
  end

  defp page(path, edge) do
    conn = if edge, do: put_req_header(build_conn(), "x-druzhok-edge", edge), else: build_conn()
    get(conn, path).status
  end

  test "no edge header, a wrong one, or none configured: 404 for API, page and bundle", %{
    conn: conn
  } do
    asset = real_asset()
    assert page(asset, @edge) == 200 and page("/app/", @edge) == 200

    assert api(conn, "/app/api/bot", edge: nil).status == 404
    assert api(build_conn(), "/app/api/bot", edge: "wrong").status == 404

    for edge <- [nil, "wrong"], path <- ["/app/", asset] do
      assert page(path, edge) == 404, "#{path} with #{inspect(edge)}"
    end

    Application.delete_env(:druzhok, :edge_secret)
    assert api(build_conn(), "/app/api/bot").status == 404
    assert page("/app/", @edge) == 404
    assert page(asset, @edge) == 404
  end

  test "refusals use ruoc's error envelope", %{conn: conn, inst: inst} do
    c = api(conn, "/app/api/bot", user: 789)
    assert {c.status, error_type(c)} == {403, "not_owner"}

    c = api(build_conn(), "/app/api/bot", bot: "999")
    assert {c.status, error_type(c)} == {404, "not_found"}

    c = api(build_conn(), "/app/api/bot", init: "auth_date=1&user=%7B%7D")
    assert {c.status, error_type(c)} == {401, "init_invalid"}

    stale = F.build(123, @token, 456, auth_date: System.system_time(:second) - 100_000)
    c = api(build_conn(), "/app/api/bot", init: stale)
    assert {c.status, error_type(c)} == {401, "init_stale"}

    # Signed by a bot that knows its token but not Telegram's key.
    {_pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    c = api(build_conn(), "/app/api/bot", init: F.build(123, @token, 456, priv: priv))
    assert {c.status, error_type(c)} == {401, "init_invalid"}

    Repo.update!(Ecto.Changeset.change(inst, cabinet_off: true))
    c = api(build_conn(), "/app/api/bot")
    assert {c.status, error_type(c)} == {403, "cabinet_off"}

    Repo.update!(Ecto.Changeset.change(inst, cabinet_off: false, delete_requested: true))
    c = api(build_conn(), "/app/api/bot")
    assert {c.status, error_type(c)} == {404, "not_found"}
  end

  describe "POST /app/api/settings" do
    setup do
      stub = Druzhok.RuocStub.start()
      # With an empty cache the panel's bot view fetches the catalogue in a background
      # task, which can reach the stub after its agent stopped and fail the test.
      Druzhok.Ruoc.models()
      %{stub: stub}
    end

    test "saves, answers the bot view with apply, and restarts nothing", %{conn: conn, inst: inst} do
      Repo.update!(Ecto.Changeset.change(inst, active: true))

      c =
        api(conn, "/app/api/settings",
          post: %{changes: %{"language" => "en", "timezone" => "Asia/Almaty"}}
        )

      assert c.status == 200
      bot = Jason.decode!(c.resp_body)["bot"]
      assert bot["settings"]["language"] == "en"
      assert bot["settings"]["timezone"] == "Asia/Almaty"
      assert bot["apply"] == %{"state" => "waiting", "error" => nil}

      row = Repo.get!(Instance, inst.id)
      assert {row.settings_seq, row.start_seq} == {1, inst.start_seq}
    end

    test "group pictures: read on by default, saved off for a quiet restart", %{
      conn: conn,
      inst: inst
    } do
      Repo.update!(Ecto.Changeset.change(inst, active: true, image_gen_enabled: true))

      assert Jason.decode!(api(conn, "/app/api/bot").resp_body)["settings"][
               "group_images_enabled"
             ] == true

      c = api(conn, "/app/api/settings", post: %{changes: %{"group_images_enabled" => false}})

      assert c.status == 200
      assert Jason.decode!(c.resp_body)["bot"]["settings"]["group_images_enabled"] == false
      row = Repo.get!(Instance, inst.id)

      assert {row.group_images_enabled, row.settings_seq, row.start_seq} ==
               {false, 1, inst.start_seq}

      c = api(conn, "/app/api/settings", post: %{changes: %{"group_images_enabled" => "no"}})
      assert c.status == 400
      assert Repo.get!(Instance, inst.id).group_images_enabled == false
    end

    test "refusals in the envelope; nothing is written", %{conn: conn, inst: inst} do
      for {changes, type} <- [
            {%{"model" => "x"}, "unknown_setting"},
            {%{"telegram_token" => "x"}, "unknown_setting"},
            {%{"language" => "en", "timezone" => "Nowhere"}, "invalid_setting"},
            {%{"image_gen_model" => "ruoc-flux-pro"}, "images_off"}
          ] do
        c = api(build_conn(), "/app/api/settings", post: %{changes: changes})
        assert {c.status, error_type(c)} == {400, type}, inspect(changes)
      end

      c = api(conn, "/app/api/settings", post: %{other: 1})
      assert {c.status, error_type(c)} == {400, "invalid_setting"}
      assert Repo.get!(Instance, inst.id).language == inst.language
    end

    test "the same auth as every panel call", %{conn: conn, inst: inst} do
      body = [post: %{changes: %{"language" => "en"}}]
      assert api(conn, "/app/api/settings", [edge: nil] ++ body).status == 404
      c = api(build_conn(), "/app/api/settings", [user: 789] ++ body)
      assert {c.status, error_type(c)} == {403, "not_owner"}
      c = api(build_conn(), "/app/api/settings", [init: "auth_date=1&user=%7B%7D"] ++ body)
      assert {c.status, error_type(c)} == {401, "init_invalid"}
      Repo.update!(Ecto.Changeset.change(inst, cabinet_off: true))
      c = api(build_conn(), "/app/api/settings", body)
      assert {c.status, error_type(c)} == {403, "cabinet_off"}
      assert Repo.get!(Instance, inst.id).language == inst.language
    end

    test "GET /image-models passes ruoc's list through, 502 when it fails", %{
      conn: conn,
      stub: stub
    } do
      c = api(conn, "/app/api/image-models")
      assert c.status == 200

      assert [%{"id" => "ruoc-flux-klein", "default" => true, "rub_per_image" => "2"} | _] =
               Jason.decode!(c.resp_body)["models"]

      Bypass.down(stub.bypass)
      c = api(build_conn(), "/app/api/image-models")
      assert {c.status, error_type(c)} == {502, "catalogue_unavailable"}
    end
  end

  describe "POST /app/api/delete" do
    test "deletes the bot at once; the panel then has no bot", %{conn: conn, inst: inst} do
      c = api(conn, "/app/api/delete", post: %{})
      assert c.status == 200
      assert Jason.decode!(c.resp_body) == %{"deleted" => true}

      row = Repo.get!(Instance, inst.id)
      assert row.delete_requested
      refute row.active

      assert api(build_conn(), "/app/api/bot").status == 404
    end

    test "a panel opened over 10 minutes ago must be reopened first", %{conn: conn, inst: inst} do
      old = F.build(123, @token, 456, auth_date: System.system_time(:second) - 11 * 60)
      c = api(conn, "/app/api/delete", init: old, post: %{})
      assert {c.status, error_type(c)} == {401, "init_stale"}
      refute Repo.get!(Instance, inst.id).delete_requested

      # The same age still reads.
      assert api(build_conn(), "/app/api/bot", init: old).status == 200
    end

    test "not the owner: refused", %{conn: conn, inst: inst} do
      c = api(conn, "/app/api/delete", user: 789, post: %{})
      assert {c.status, error_type(c)} == {403, "not_owner"}
      refute Repo.get!(Instance, inst.id).delete_requested
    end
  end

  # Bot storage spec D2.3 (contract C1): the real sizes script on a temp tree.
  describe "storage" do
    setup %{dir: dir} do
      ws = Path.join(dir, "workspace")
      File.mkdir_p!(Path.join(ws, "Кейс ТСЖ/материалы"))
      File.write!(Path.join(ws, "Кейс ТСЖ/материалы/скан.pdf"), :binary.copy("x", 300_000))
      File.write!(Path.join(ws, "отчёт.docx"), :binary.copy("y", 50_000))
      File.mkdir_p!(Path.join(ws, "sites/blog"))
      File.write!(Path.join(ws, "sites/blog/index.html"), "<p>hi</p>")
      File.write!(Path.join(ws, ".hidden"), "h")
      File.mkdir_p!(Path.join(dir, "cache"))
      File.write!(Path.join(dir, "cache/stage.bin"), :binary.copy("z", 200_000))
      File.write!(Path.join(dir, "state.db"), :binary.copy("s", 40_000))
      File.ln_s!("/etc", Path.join(ws, "link"))
      %{ws: ws}
    end

    defp storage(path \\ nil, opts \\ []) do
      q = if path, do: "?" <> URI.encode_query(%{"path" => path}), else: ""
      api(build_conn(), "/app/api/storage" <> q, opts)
    end

    test "the workspace: kinds, entries by size, links and hidden names left out" do
      c = storage()
      assert c.status == 200
      body = Jason.decode!(c.resp_body)
      assert body["path"] == "" and body["partial"] == false and body["state"] == "ok"
      assert Enum.map(body["entries"], & &1["name"]) == ["Кейс ТСЖ", "отчёт.docx", "sites"]
      [kase, doc, _] = body["entries"]
      assert kase["dir"] and not kase["sendable"] and kase["size_kb"] >= 290
      assert doc == %{"name" => "отчёт.docx", "dir" => false, "size_kb" => doc["size_kb"], "sendable" => true}
      kinds = body["kinds"]
      assert kinds["files_kb"] >= 340 and kinds["temporary_kb"] >= 190 and kinds["history_kb"] >= 36
      assert kinds["memory_kb"] == 0 and kinds["other_kb"] == 0
      # No quota on this host: used is what was counted, no limit.
      assert body["limit_kb"] == nil and body["used_kb"] == Enum.sum(Map.values(kinds))
    end

    test "one folder down; a bad, hidden or missing path" do
      body = Jason.decode!(storage("Кейс ТСЖ").resp_body)
      assert body["path"] == "Кейс ТСЖ"
      assert [%{"name" => "материалы", "dir" => true}] = body["entries"]

      for bad <- ["../cache", "a//b", ".hidden", "/etc", "_x"],
          do: assert({bad, storage(bad).status} == {bad, 400})

      assert storage("нет").status == 404
      assert storage("link").status == 404
      assert storage("отчёт.docx").status == 404
    end

    test "the state follows the row's warning, and is ok with no limit", %{inst: inst} do
      Repo.update!(
        Ecto.Changeset.change(inst,
          disk_warned: "full",
          disk_used_kb: 1_048_000,
          disk_limit_kb: 1_310_720,
          disk_files: 10,
          disk_file_limit: 125_000
        )
      )

      assert Jason.decode!(storage().resp_body)["state"] == "full"
      Repo.update!(Ecto.Changeset.change(Repo.get!(Instance, inst.id), disk_limit_kb: 0))
      assert Jason.decode!(storage().resp_body)["state"] == "ok"
    end

    # macOS refuses such names, ext4 does not: the parser is tested on its own.
    test "a name that is not UTF-8 is left out (it could not go out as JSON)" do
      out = "e d 40 0 " <> <<0xCF, 0xF0, 0xE8>> <> "\0e f 8 100 a.txt\0Z\0"
      assert {:ok, %{entries: [%{name: "a.txt"}], complete: true}} = Druzhok.Panel.Storage.parse(out)
    end

    # druzhok-ctl exec runs it through systemd-run, which expands ${…} in its
    # arguments: every size would read 0 on the host.
    test "the sizes script has nothing systemd-run would expand" do
      refute Druzhok.Panel.Storage.script() =~ "${"
    end

    test "a subfolder is whole once its entries are; kinds only at the workspace", %{inst: inst} do
      Application.put_env(:druzhok, :panel_sizer, {__MODULE__, :cut_after_entries})
      on_exit(fn -> Application.delete_env(:druzhok, :panel_sizer) end)
      assert Jason.decode!(storage("Кейс ТСЖ").resp_body)["partial"] == false
      root = Jason.decode!(storage().resp_body)
      assert root["partial"] == true and root["kinds"]["other_kb"] == 0
      assert Repo.get!(Instance, inst.id)
    end

    test "a cut run: the unterminated record is dropped, partial, no «other»" do
      out = "e f 8 100 a.txt\0e d 40 0 папка\0k 48 .\0e f 9 9 обре"
      assert {:ok, %{entries: [_, _], complete: false}} = Druzhok.Panel.Storage.parse(out)
      assert {:ok, %{complete: true}} = Druzhok.Panel.Storage.parse(out <> "\0Z\0")
      assert Druzhok.Panel.Storage.parse("X\0") == :not_found
    end

    test "delete: a file, then a folder with all in it; the answer is its folder", %{ws: ws} do
      c = api(build_conn(), "/app/api/storage/delete", post: %{"path" => "Кейс ТСЖ/материалы/скан.pdf"})
      assert c.status == 200
      assert Jason.decode!(c.resp_body)["path"] == "Кейс ТСЖ/материалы"
      refute File.exists?(Path.join(ws, "Кейс ТСЖ/материалы/скан.pdf"))

      c = api(build_conn(), "/app/api/storage/delete", post: %{"path" => "Кейс ТСЖ"})
      assert c.status == 200
      refute File.exists?(Path.join(ws, "Кейс ТСЖ"))
      assert Enum.map(Jason.decode!(c.resp_body)["entries"], & &1["name"]) == ["отчёт.docx", "sites"]
    end

    test "delete refuses the workspace, sites, links, a bad path and stale init data", %{ws: ws} do
      del = fn path, opts -> api(build_conn(), "/app/api/storage/delete", [post: %{"path" => path}] ++ opts) end

      assert {del.("", []).status, error_type(del.("", []))} == {403, "refused"}
      assert del.("sites", []).status == 403
      assert del.("sites/blog/index.html", []).status == 403
      assert del.("link", []).status == 403
      assert del.("../cache", []).status == 400
      assert del.("нет", []).status == 404

      old = F.build(123, @token, 456, auth_date: System.system_time(:second) - 11 * 60)
      c = del.("отчёт.docx", init: old)
      assert {c.status, error_type(c)} == {401, "init_stale"}

      assert File.exists?(Path.join(ws, "sites/blog/index.html"))
      assert File.exists?(Path.join(ws, "отчёт.docx"))
      assert File.exists?("/etc/hosts")
    end

    test "send: a file to the owner through the bot; folders, links and big files refused", %{ws: ws} do
      bypass = Bypass.open()
      Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{bypass.port}")
      on_exit(fn -> Application.delete_env(:druzhok, :telegram_api_base) end)
      test = self()

      Bypass.expect_once(bypass, "POST", "/bot#{@token}/sendDocument", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
        send(test, {:sent, raw})
        Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{}}))
      end)

      c = api(build_conn(), "/app/api/storage/send", post: %{"path" => "отчёт.docx"})
      assert {c.status, Jason.decode!(c.resp_body)} == {200, %{"sent" => true}}
      assert_receive {:sent, raw}
      assert raw =~ ~s(name="chat_id"\r\n\r\n456)
      assert raw =~ "отчёт.docx"

      File.write!(Path.join(ws, "big.bin"), :binary.copy("b", 16 * 1024 * 1024 + 1))
      send_ = fn path -> api(build_conn(), "/app/api/storage/send", post: %{"path" => path}) end
      assert send_.("big.bin").status == 413
      assert send_.("Кейс ТСЖ").status == 404
      assert send_.("link").status == 404
      assert send_.("").status == 404
    end
  end

  describe "new chat" do
    setup %{inst: inst} do
      # Test rows reuse ids after a rollback; the throttle is keyed by id.
      DruzhokWebWeb.Panel.Limiter.reset({:new_chat, inst.id})
      bypass = Bypass.open()
      prev = Application.get_env(:druzhok, :telegram_api_base)
      Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{bypass.port}")

      on_exit(fn ->
        if prev,
          do: Application.put_env(:druzhok, :telegram_api_base, prev),
          else: Application.delete_env(:druzhok, :telegram_api_base)
      end)

      %{bypass: bypass}
    end

    defp expect_message(bypass, status \\ 200) do
      test = self()

      Bypass.expect_once(bypass, "POST", "/bot#{@token}/sendMessage", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test, {:message, Jason.decode!(raw)})

        if status == 200,
          do: Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{"message_id":7}})),
          else:
            Plug.Conn.resp(
              conn,
              status,
              ~s({"ok":false,"description":"Forbidden: bot was blocked by the user"})
            )
      end)
    end

    test "the bot sends its owner a tappable /new; a second tap within 10 s is a 429", %{
      conn: conn,
      bypass: bypass
    } do
      expect_message(bypass)

      c = api(conn, "/app/api/new-chat", post: %{})
      assert {c.status, c.resp_body} == {204, ""}
      assert_receive {:message, msg}
      assert msg["chat_id"] == 456
      assert msg["text"] == "Чтобы начать новый разговор, нажмите /new"
      offset = String.length("Чтобы начать новый разговор, нажмите ")
      assert msg["entities"] == [%{"type" => "bot_command", "offset" => offset, "length" => 4}]

      c = api(build_conn(), "/app/api/new-chat", post: %{})
      assert {c.status, error_type(c)} == {429, "new_chat_recent"}
      refute_receive {:message, _}
    end

    test "in the bot's language", %{conn: conn, bypass: bypass, inst: inst} do
      Repo.update!(Ecto.Changeset.change(inst, language: "en"))
      expect_message(bypass)

      assert api(conn, "/app/api/new-chat", post: %{}).status == 204

      assert_receive {:message,
                      %{"text" => "To start a new conversation, tap /new", "entities" => [e]}}

      assert {e["offset"], e["length"]} == {33, 4}
    end

    # The slot's row, as ms left: {{:once, key}, :once, {until, ref}}.
    defp held_ms(key) do
      case :ets.lookup(:druzhok_panel_limiter, {:once, key}) do
        [{_, :once, {until, _}}] -> until - System.monotonic_time(:millisecond)
        [] -> nil
      end
    end

    test "the slot is held well past 10 s while the send runs, then 10 s from the message", %{
      conn: conn,
      bypass: bypass,
      inst: inst
    } do
      key = {:new_chat, inst.id}
      test = self()

      Bypass.expect_once(bypass, "POST", "/bot#{@token}/sendMessage", fn conn ->
        send(test, {:held_during_send, held_ms(key)})
        Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{}}))
      end)

      assert api(conn, "/app/api/new-chat", post: %{}).status == 204
      assert_receive {:held_during_send, during}
      assert during > 50_000
      assert held_ms(key) in 1..10_000
    end

    test "a reply that is not JSON is a 502 and frees the slot", %{
      conn: conn,
      bypass: bypass,
      inst: inst
    } do
      Bypass.expect_once(bypass, "POST", "/bot#{@token}/sendMessage", fn conn ->
        Plug.Conn.resp(conn, 200, "<html>bad gateway</html>")
      end)

      c = api(conn, "/app/api/new-chat", post: %{})
      assert {c.status, error_type(c)} == {502, "telegram_failed"}
      assert held_ms({:new_chat, inst.id}) == nil
    end

    test "a send over the time bound is given up: 502, slot freed", %{conn: conn, inst: inst} do
      Application.put_env(:druzhok, :panel_new_chat_timeout_ms, 100)
      on_exit(fn -> Application.delete_env(:druzhok, :panel_new_chat_timeout_ms) end)

      # A server that takes the connection and never answers. (Bypass reports
      # the handler cut off at the client's give-up as the test's own exit.)
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      silent =
        spawn(fn ->
          {:ok, _sock} = :gen_tcp.accept(listen)
          Process.sleep(:infinity)
        end)

      :ok = :gen_tcp.controlling_process(listen, silent)
      on_exit(fn -> Process.exit(silent, :kill) end)
      Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{port}")

      c = api(conn, "/app/api/new-chat", post: %{})
      assert {c.status, error_type(c)} == {502, "telegram_failed"}
      assert held_ms({:new_chat, inst.id}) == nil
    end

    test "a late finish does not touch a later taker's slot" do
      alias DruzhokWebWeb.Panel.Limiter
      key = {:new_chat, :late}
      Limiter.reset(key)
      assert {:ok, old} = Limiter.take(key, 0)
      assert {:ok, new} = Limiter.take(key, 60)
      Limiter.forget(key, old)
      Limiter.hold(key, old, 1)
      assert held_ms(key) > 50_000
      assert Limiter.take(key, 60) == :busy
      Limiter.forget(key, new)
      assert held_ms(key) == nil
    end

    test "Telegram not answering is a 502", %{conn: conn, bypass: bypass} do
      Bypass.down(bypass)
      c = api(conn, "/app/api/new-chat", post: %{})
      assert {c.status, error_type(c)} == {502, "telegram_failed"}
    end

    test "only the owner", %{conn: conn} do
      c = api(conn, "/app/api/new-chat", user: 789, post: %{})
      assert {c.status, error_type(c)} == {403, "not_owner"}
    end

    test "Telegram refusing is a 502, and the owner may try again at once", %{
      conn: conn,
      bypass: bypass
    } do
      expect_message(bypass, 403)
      c = api(conn, "/app/api/new-chat", post: %{})
      assert {c.status, error_type(c)} == {502, "telegram_failed"}

      expect_message(bypass)
      assert api(build_conn(), "/app/api/new-chat", post: %{}).status == 204
    end

    # The panel's auth already needs the owner and the token; the action
    # checks again, since it sends with them.
    test "a bot with no owner chat is a 409", %{conn: conn, inst: inst} do
      c =
        conn
        |> Plug.Conn.assign(:instance, %{inst | owner_telegram_id: nil})
        |> DruzhokWebWeb.PanelController.new_chat(%{})

      assert {c.status, error_type(c)} == {409, "no_owner"}

      c =
        build_conn()
        |> Plug.Conn.assign(:instance, %{inst | telegram_token: nil})
        |> DruzhokWebWeb.PanelController.new_chat(%{})

      assert c.status == 409
    end
  end

  @doc false
  def cut_after_entries(_name, _rel), do: "e f 8 100 a.txt\0E\0k 4 ../cache\0"

  describe "groups" do
    alias Druzhok.GroupChats

    defp seen_group(inst, status \\ "pending") do
      Repo.insert!(%GroupChats{instance_id: inst.id, chat_id: -100, title: "Дача", status: status})
    end

    defp webhook(inst),
      do: Repo.update!(Ecto.Changeset.change(inst, telegram_mode: "webhook", active: true))

    test "GET lists this bot's groups", %{conn: conn, inst: inst} do
      seen_group(inst)
      c = api(conn, "/app/api/groups")
      assert c.status == 200

      assert Jason.decode!(c.resp_body) == %{
               "groups" => [%{"chat_id" => -100, "title" => "Дача", "status" => "pending"}]
             }
    end

    test "approve: an awake bot restarts, and the answer carries the list", %{conn: conn, inst: inst} do
      inst = webhook(inst)
      seen_group(inst)

      c = api(conn, "/app/api/groups/-100", post: %{action: "approve"})
      assert c.status == 200
      body = Jason.decode!(c.resp_body)
      assert [%{"status" => "approved"}] = body["groups"]
      assert body["bot"]["name"] == inst.name

      assert Repo.get!(Instance, inst.id).start_seq == inst.start_seq + 1
      assert Repo.get_by!(GroupChats, chat_id: -100, instance_id: inst.id).decided_by == 456
    end

    test "block and remove do not restart", %{conn: conn, inst: inst} do
      inst = webhook(inst)
      seen_group(inst, "approved")

      assert api(conn, "/app/api/groups/-100", post: %{action: "block"}).status == 200
      assert Repo.get!(Instance, inst.id).start_seq == inst.start_seq

      c = api(build_conn(), "/app/api/groups/-100", post: %{action: "remove"})
      assert Jason.decode!(c.resp_body)["groups"] == []
      assert Repo.get!(Instance, inst.id).start_seq == inst.start_seq
    end

    test "init data over 10 minutes old must be renewed", %{conn: conn, inst: inst} do
      inst = webhook(inst)
      row = seen_group(inst)
      old = F.build(123, @token, 456, auth_date: System.system_time(:second) - 11 * 60)

      c = api(conn, "/app/api/groups/-100", init: old, post: %{action: "approve"})
      assert {c.status, error_type(c)} == {401, "init_stale"}
      assert Repo.get!(GroupChats, row.id).status == "pending"
    end

    test "not the owner: refused", %{conn: conn, inst: inst} do
      inst = webhook(inst)
      row = seen_group(inst)

      c = api(conn, "/app/api/groups/-100", user: 789, post: %{action: "approve"})
      assert {c.status, error_type(c)} == {403, "not_owner"}
      assert Repo.get!(GroupChats, row.id).status == "pending"
    end

    test "another bot's group, a bad id or a bad action", %{conn: conn, inst: inst} do
      inst = webhook(inst)
      other = Repo.insert!(%Instance{name: "other#{System.unique_integer([:positive])}", model: "m", workspace: "/tmp/o"})
      seen_group(other)

      assert api(conn, "/app/api/groups/-100", post: %{action: "approve"}).status == 404
      assert api(build_conn(), "/app/api/groups/abc", post: %{action: "approve"}).status == 404
      assert api(build_conn(), "/app/api/groups/-99999999999999999999", post: %{action: "approve"}).status == 404

      seen_group(inst)
      assert api(build_conn(), "/app/api/groups/-100", post: %{action: "explode"}).status == 400
      assert api(build_conn(), "/app/api/groups/-100", post: %{}).status == 400
    end

    test "a polling bot cannot approve", %{conn: conn, inst: inst} do
      seen_group(inst)
      c = api(conn, "/app/api/groups/-100", post: %{action: "approve"})
      assert {c.status, error_type(c)} == {409, "groups_polling"}
    end
  end

  describe "group privacy" do
    setup do
      bypass = Bypass.open()
      prev = Application.get_env(:druzhok, :telegram_api_base)
      Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{bypass.port}")

      on_exit(fn ->
        Application.delete_env(:druzhok, :test_profiles)

        if prev,
          do: Application.put_env(:druzhok, :telegram_api_base, prev),
          else: Application.delete_env(:druzhok, :telegram_api_base)
      end)

      %{bypass: bypass}
    end

    # Telegram as the bot sees it: setMySettings stores the value, getMe reads it
    # back, and the panel's own getMe (`:test_profiles`) follows.
    defp telegram(bypass) do
      test = self()

      Bypass.expect(bypass, "POST", "/:bot/:method", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        ["", bot, method] = String.split(conn.request_path, "/")
        assert bot == "bot" <> @token

        result =
          case method do
            "setMySettings" ->
              on = Jason.decode!(raw)["can_read_all_group_messages"]
              send(test, {:set, on})
              me = %{"first_name" => "Ромик", "username" => "romik_bot", "can_read_all_group_messages" => on}
              Application.put_env(:druzhok, :test_profiles, %{@token => me})
              true

            "getMe" ->
              Application.get_env(:druzhok, :test_profiles)[@token]
          end

        Plug.Conn.resp(conn, 200, Jason.encode!(%{"ok" => true, "result" => result}))
      end)
    end

    test "switches it at Telegram and answers with what getMe now says", %{conn: conn, bypass: bypass} do
      telegram(bypass)

      c = api(conn, "/app/api/group-privacy", post: %{on: true})
      assert c.status == 200
      assert Jason.decode!(c.resp_body)["bot"]["settings"]["read_all_group_messages"] == true
      assert_received {:set, true}

      c = api(build_conn(), "/app/api/group-privacy", post: %{on: false})
      assert Jason.decode!(c.resp_body)["bot"]["settings"]["read_all_group_messages"] == false
      assert_received {:set, false}
    end

    test "a 502 after Telegram took the change: the next read shows Telegram's value", %{conn: conn, bypass: bypass} do
      me = fn on -> %{"first_name" => "Ромик", "username" => "romik_bot", "can_read_all_group_messages" => on} end
      Druzhok.Panel.forget_profile(@token)
      Application.put_env(:druzhok, :test_profiles, %{@token => me.(false)})
      assert Jason.decode!(api(conn, "/app/api/bot").resp_body)["settings"]["read_all_group_messages"] == false

      # setMySettings goes through, the confirming getMe fails.
      Bypass.expect(bypass, fn conn ->
        case conn.request_path do
          "/bot" <> _ = path ->
            if String.ends_with?(path, "/setMySettings") do
              Application.put_env(:druzhok, :test_profiles, %{@token => me.(true)})
              Plug.Conn.resp(conn, 200, Jason.encode!(%{"ok" => true, "result" => true}))
            else
              Plug.Conn.resp(conn, 500, "")
            end
        end
      end)

      c = api(build_conn(), "/app/api/group-privacy", post: %{on: true})
      assert {c.status, error_type(c)} == {502, "telegram_failed"}

      c = api(build_conn(), "/app/api/bot")
      assert Jason.decode!(c.resp_body)["settings"]["read_all_group_messages"] == true
    end

    test "Telegram not answering is a 502", %{conn: conn, bypass: bypass} do
      Bypass.down(bypass)
      c = api(conn, "/app/api/group-privacy", post: %{on: true})
      assert {c.status, error_type(c)} == {502, "telegram_failed"}
    end

    test "init data over 10 minutes old must be renewed; a bad body is refused", %{conn: conn} do
      old = F.build(123, @token, 456, auth_date: System.system_time(:second) - 11 * 60)
      c = api(conn, "/app/api/group-privacy", init: old, post: %{on: true})
      assert {c.status, error_type(c)} == {401, "init_stale"}

      assert api(build_conn(), "/app/api/group-privacy", post: %{on: "yes"}).status == 400
      assert api(build_conn(), "/app/api/group-privacy", post: %{}).status == 400
    end
  end

  describe "skills" do
    setup %{dir: dir} do
      for {rel, body} <- [
            {"skills/notes/SKILL.md", "---\nname: daily\ndescription: Заметки\n---\nтело"},
            {"skills/cat/mine/SKILL.md", "---\nname: mine\n---\nтело"},
            {"skills/github/gh/SKILL.md", "---\nname: gh\ndescription: Гитхаб\n---\nтело"},
            {"skills/.bundled_manifest", "gh:abc\n"}
          ] do
        path = Path.join(dir, rel)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, body)
      end

      :ok
    end

    test "GET /skills has both groups; `skills` keeps its meaning", %{conn: conn} do
      body = Jason.decode!(api(conn, "/app/api/skills").resp_body)
      assert Enum.map(body["skills"], & &1["name"]) == ["daily", "mine"]
      assert hd(body["skills"])["path"] == ["notes"]

      assert [%{"name" => "gh", "path" => ["github", "gh"], "description" => "Гитхаб"}] =
               body["system"]

      assert Jason.decode!(api(build_conn(), "/app/api/files").resp_body)["skills"] ==
               %{"own" => 2, "bundled" => 1}
    end

    test "both groups open; only own ones edit; a path outside both is 404", %{conn: conn} do
      own = Jason.decode!(api(conn, "/app/api/skills/notes").resp_body)
      assert own["editable"] == true and own["limit"] == 100_000 and is_binary(own["sha256"])

      nested = Jason.decode!(api(build_conn(), "/app/api/skills/cat/mine").resp_body)
      assert nested["editable"] == true

      system = api(build_conn(), "/app/api/skills/github/gh")
      assert system.status == 200
      assert Jason.decode!(system.resp_body)["editable"] == false

      assert api(build_conn(), "/app/api/skills/github/none").status == 404
      assert api(build_conn(), "/app/api/skills/none").status == 404
      assert api(build_conn(), "/app/api/skills/..%2Fetc").status == 404
    end
  end

  describe "GET /files/:kind" do
    test "a missing memory file is an empty page to fill in", %{conn: conn} do
      c = api(conn, "/app/api/files/memory")
      assert c.status == 200

      assert %{"text" => "", "sha256" => nil, "editable" => true, "limit" => 2200} =
               Jason.decode!(c.resp_body)

      assert get_resp_header(c, "cache-control") == ["no-store"]
      assert Jason.decode!(api(build_conn(), "/app/api/files/user").resp_body)["limit"] == 1375
    end

    test "SOUL.md has its hash; without one it is 404", %{conn: conn, dir: dir} do
      body = Jason.decode!(api(conn, "/app/api/files/soul").resp_body)
      assert body["editable"] == true and body["limit"] == 20_000
      assert body["sha256"] == :crypto.hash(:sha256, "# Вася") |> Base.encode16(case: :lower)

      File.rm!(Path.join(dir, "SOUL.md"))
      assert api(build_conn(), "/app/api/files/soul").status == 404
    end
  end

  # Records the job the script would get on stdin, and answers what the test set.
  defmodule Saver do
    def run(name, dir, job) do
      send(Application.get_env(:druzhok, :panel_saver_test), {:saved, name, dir, job})

      Application.get_env(
        :druzhok,
        :panel_saver_reply,
        {~s({"sha256":"#{String.duplicate("a", 64)}","modified_at":"2026-10-31T10:00:00Z"}\n), 0}
      )
    end

    def slow(_name, _dir, _path) do
      Process.sleep(:infinity)
    end
  end

  describe "saving" do
    setup do
      Application.put_env(:druzhok, :panel_saver, {Saver, :run})
      Application.put_env(:druzhok, :panel_saver_test, self())

      on_exit(fn ->
        for k <- [:panel_saver, :panel_saver_test, :panel_saver_reply, :panel_save_timeout_ms],
            do: Application.delete_env(:druzhok, k)
      end)

      :ok
    end

    defp reply_with(out, code \\ 0),
      do: Application.put_env(:druzhok, :panel_saver_reply, {out, code})

    # Nothing of a save is ever written next to the tenant dirs.
    defp hand_overs(dir) do
      dir |> Path.dirname() |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "."))
    end

    test "POST /files/:kind hands over the input and answers the hash", %{
      conn: conn,
      inst: inst,
      dir: dir
    } do
      c = api(conn, "/app/api/files/memory", post: %{text: "запись", base_sha256: nil})
      assert c.status == 200
      assert get_resp_header(c, "cache-control") == ["no-store"]

      assert Jason.decode!(c.resp_body) == %{
               "sha256" => String.duplicate("a", 64),
               "modified_at" => "2026-10-31T10:00:00Z"
             }

      name = inst.name
      assert_received {:saved, ^name, ^dir, job}

      assert Jason.decode!(job) == %{
               "target" => ["memories", "MEMORY.md"],
               "kind" => "memory",
               "base_sha256" => nil,
               "text" => "запись",
               "limit" => 2200
             }

      assert hand_overs(dir) == []
    end

    test "each route names its target and limit", %{conn: conn, dir: dir} do
      path = Path.join(dir, "skills/cat/mine/SKILL.md")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "---\nname: mine\n---\nтело")
      File.mkdir_p!(Path.join(dir, "skills/solo"))
      File.write!(Path.join(dir, "skills/solo/SKILL.md"), "---\nname: solo\n---\nтело")
      base = String.duplicate("b", 64)

      for {route, target, kind, limit} <- [
            {"files/soul", ["SOUL.md"], "soul", 20_000},
            {"files/user", ["memories", "USER.md"], "user", 1375},
            {"skills/solo", ["skills", "solo", "SKILL.md"], "skill", 100_000},
            {"skills/cat/mine", ["skills", "cat", "mine", "SKILL.md"], "skill", 100_000}
          ] do
        c = api(conn, "/app/api/" <> route, post: %{text: "t", base_sha256: base})
        assert c.status == 200, route
        assert_received {:saved, _, _, job}

        assert %{"target" => ^target, "kind" => ^kind, "limit" => ^limit, "base_sha256" => ^base} =
                 Jason.decode!(job)
      end
    end

    test "refused up front, running nothing", %{conn: conn, dir: dir} do
      for {route, body, status, type} <- [
            {"files/soul", %{text: 1}, 422, "invalid_text"},
            {"files/soul", %{}, 422, "invalid_text"},
            {"files/soul", %{text: "x", base_sha256: "nothex"}, 422, "invalid_text"},
            {"files/soul", %{text: "x", base_sha256: 5}, 422, "invalid_text"},
            {"files/soul", %{text: String.duplicate("x", 512 * 1024 + 1)}, 422, "too_long"},
            {"files/jobs", %{text: "x"}, 404, "not_found"},
            {"skills/none", %{text: "x"}, 404, "not_found"},
            {"skills/none/none", %{text: "x"}, 404, "not_found"}
          ] do
        c = api(conn, "/app/api/" <> route, post: body)
        assert {c.status, error_type(c)} == {status, type}, inspect({route, Map.keys(body)})
        assert get_resp_header(c, "cache-control") == ["no-store"]
      end

      refute_received {:saved, _, _, _}
      assert hand_overs(dir) == []

      big = api(conn, "/app/api/files/soul", post: %{text: String.duplicate("x", 512 * 1024 + 1)})
      assert Jason.decode!(big.resp_body)["error"]["limit"] == 20_000
    end

    test "a system skill is 404, running nothing", %{conn: conn, dir: dir} do
      File.mkdir_p!(Path.join(dir, "skills/github/gh"))
      File.write!(Path.join(dir, "skills/github/gh/SKILL.md"), "---\nname: gh\n---\nтело")
      File.write!(Path.join(dir, "skills/.bundled_manifest"), "gh:abc\n")

      c = api(conn, "/app/api/skills/github/gh", post: %{text: "x", base_sha256: nil})
      assert {c.status, error_type(c)} == {404, "not_found"}
      refute_received {:saved, _, _, _}
    end

    test "the script's answers map to the API's", %{conn: conn} do
      for {out, status, type, extra} <- [
            {~s({"error":"too_long","limit":2200}\n), 422, "too_long", %{"limit" => 2200}},
            {~s({"error":"invalid_text"}\n), 422, "invalid_text", %{}},
            {~s({"error":"empty_soul"}\n), 422, "empty_soul", %{}},
            {~s({"error":"invalid_skill"}\n), 422, "invalid_skill", %{}},
            {~s({"error":"blocked_entry","entry":"начало"}\n), 422, "blocked_entry",
             %{"entry" => "начало"}},
            {~s({"error":"file_changed"}\n), 409, "file_changed", %{}},
            {~s({"error":"save_failed"}\n), 500, "save_failed", %{}}
          ] do
        reply_with(out)
        c = api(conn, "/app/api/files/memory", post: %{text: "x", base_sha256: nil})
        assert {c.status, error_type(c)} == {status, type}, out
        assert Map.take(Jason.decode!(c.resp_body)["error"], Map.keys(extra)) == extra
      end
    end

    test "any other output is 500 save_failed", %{conn: conn, dir: dir} do
      good = ~s({"sha256":"#{String.duplicate("a", 64)}","modified_at":"2026-10-31T10:00:00Z"})

      for {out, code} <- [
            {"", 0},
            {"Traceback (most recent call last)\n", 1},
            {"not json\n", 0},
            {"[1,2]\n", 0},
            {"{}\n", 0},
            {"warning: something\n" <> good <> "\n", 0},
            {good <> "\n" <> good <> "\n", 0},
            {good <> "\n", 1},
            {~s({"sha256":"short","modified_at":"2026-10-31T10:00:00Z"}\n), 0},
            {~s({"sha256":"#{String.duplicate("a", 64)}","modified_at":"<script>"}\n), 0},
            {~s({"sha256":"#{String.duplicate("a", 64)}","modified_at":7}\n), 0},
            {~s({"error":"too_long"}\n), 0},
            {~s({"error":"too_long","limit":"много"}\n), 0},
            {~s({"error":"blocked_entry","entry":5}\n), 0},
            {~s({"error":"other"}\n), 0}
          ] do
        reply_with(out, code)
        c = api(conn, "/app/api/files/memory", post: %{text: "x", base_sha256: nil})
        assert {c.status, error_type(c)} == {500, "save_failed"}, out
        refute c.resp_body =~ "Traceback"
        assert hand_overs(dir) == []
      end
    end

    test "a failure's reason is logged as a plain word and never answered", %{
      conn: conn,
      inst: inst
    } do
      for {reason, shown} <- [
            {"PermissionError", "PermissionError"},
            {"evil\\nFAKE log line", "unknown"}
          ] do
        reply_with(~s({"error":"save_failed","reason":"#{reason}"}\n))

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            c = api(conn, "/app/api/files/memory", post: %{text: "x", base_sha256: nil})
            assert {c.status, error_type(c)} == {500, "save_failed"}
            refute c.resp_body =~ reason
          end)

        assert log =~ "the save for #{inst.name} failed: #{shown}"
        refute log =~ "FAKE"
      end
    end

    test "a blocked entry's start is cut to 60 characters", %{conn: conn} do
      reply_with(
        Jason.encode!(%{error: "blocked_entry", entry: String.duplicate("я", 500)}) <> "\n"
      )

      c = api(conn, "/app/api/files/memory", post: %{text: "x", base_sha256: nil})
      assert Jason.decode!(c.resp_body)["error"]["entry"] == String.duplicate("я", 60)
    end

    test "a run past the limit is save_failed, and the hand-over file goes", %{
      conn: conn,
      dir: dir
    } do
      Application.put_env(:druzhok, :panel_saver, {Saver, :slow})
      Application.put_env(:druzhok, :panel_save_timeout_ms, 50)
      c = api(conn, "/app/api/files/memory", post: %{text: "x", base_sha256: nil})
      assert {c.status, error_type(c)} == {500, "save_failed"}
      assert hand_overs(dir) == []
    end

    test "init data over an hour old is init_stale; it still reads", %{conn: conn} do
      old = F.build(123, @token, 456, auth_date: System.system_time(:second) - 61 * 60)
      c = api(conn, "/app/api/files/memory", init: old, post: %{text: "x", base_sha256: nil})
      assert {c.status, error_type(c)} == {401, "init_stale"}
      refute_received {:saved, _, _, _}
      assert api(build_conn(), "/app/api/files/memory", init: old).status == 200

      fresh = F.build(123, @token, 456, auth_date: System.system_time(:second) - 59 * 60)

      c =
        api(build_conn(), "/app/api/files/memory",
          init: fresh,
          post: %{text: "x", base_sha256: nil}
        )

      assert c.status == 200
    end

    test "the same auth as every panel call", %{conn: conn, inst: inst} do
      body = [post: %{text: "x", base_sha256: nil}]
      assert api(conn, "/app/api/files/memory", [edge: nil] ++ body).status == 404
      c = api(build_conn(), "/app/api/files/memory", [user: 789] ++ body)
      assert {c.status, error_type(c)} == {403, "not_owner"}
      c = api(build_conn(), "/app/api/skills/x", [user: 789] ++ body)
      assert {c.status, error_type(c)} == {403, "not_owner"}
      c = api(build_conn(), "/app/api/files/memory", [init: "auth_date=1&user=%7B%7D"] ++ body)
      assert {c.status, error_type(c)} == {401, "init_invalid"}
      Repo.update!(Ecto.Changeset.change(inst, cabinet_off: true))
      c = api(build_conn(), "/app/api/files/memory", body)
      assert {c.status, error_type(c)} == {403, "cabinet_off"}
      refute_received {:saved, _, _, _}
    end

    test "a save does not wake or restart the bot, or touch settings", %{conn: conn, inst: inst} do
      Repo.update!(Ecto.Changeset.change(inst, active: true, sleeping: true))
      before = Repo.get!(Instance, inst.id)

      assert api(conn, "/app/api/files/memory", post: %{text: "x", base_sha256: nil}).status ==
               200

      row = Repo.get!(Instance, inst.id)
      assert row.sleeping and row.active

      assert {row.settings_seq, row.start_seq, row.stop_seq} ==
               {before.settings_seq, before.start_seq, before.stop_seq}

      assert Druzhok.BotManager.status(inst.name) == "inactive"
    end
  end

  test "61 requests a minute from one address are refused", %{conn: conn} do
    statuses = for _ <- 1..61, do: api(conn, "/app/api/bot", ip: "198.51.100.7").status
    assert Enum.count(statuses, &(&1 == 200)) == 60
    c = api(build_conn(), "/app/api/bot", ip: "198.51.100.7")
    assert {c.status, error_type(c)} == {429, "rate_limit_error"}
  end

  describe "voice and music" do
    setup %{inst: inst} do
      stub = Druzhok.RuocStub.start() |> Druzhok.AudioStub.start()
      Druzhok.Ruoc.models()
      Application.put_env(:druzhok, :music_submit, :sync)
      on_exit(fn -> Application.delete_env(:druzhok, :music_submit) end)
      inst = Repo.update!(Ecto.Changeset.change(inst, ruoc_api_key: "ruoc_key_panel"))
      %{stub: stub, inst: inst}
    end

    defp song(inst, attrs \\ []) do
      Repo.insert!(
        struct(
          %Druzhok.Music.Job{instance_id: inst.id, status: "awaiting_owner",
            token: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
            request: %{"model" => "ruoc-mureka", "text" => "песня про кота"}, quoted_kopecks: 1500,
            model: "ruoc-mureka", format: "mp3", caption: "песня про кота"},
          attrs
        )
      )
    end

    test "GET /voice-models: ruoc's speech models and the default pair; 502 when ruoc is down", %{conn: conn, stub: stub} do
      c = api(conn, "/app/api/voice-models")
      body = Jason.decode!(c.resp_body)
      assert Enum.map(body["models"], & &1["id"]) == ["ruoc-tts-fast", "ruoc-tts-plain", "ruoc-tts-short"]
      assert hd(body["models"])["voices"] |> hd() |> Map.get("sample_url") =~ "https://dl.oldey.dev/"
      assert body["default"] == %{"model" => "ruoc-tts-fast", "voice" => "alice"}

      Bypass.down(stub.bypass)
      Druzhok.Ruoc.reset_audio_cache()
      c = api(build_conn(), "/app/api/voice-models")
      assert {c.status, error_type(c)} == {502, "catalogue_unavailable"}
    end

    test "the voice is saved as a pair, live: no restart pending", %{conn: conn, inst: inst} do
      Repo.update!(Ecto.Changeset.change(inst, active: true))
      c = api(conn, "/app/api/settings", post: %{changes: %{"tts_model" => "ruoc-tts-fast", "tts_voice" => "boris"}})
      assert c.status == 200
      bot = Jason.decode!(c.resp_body)["bot"]
      assert bot["settings"]["tts_voice"] == "boris"
      assert bot["settings"]["tts_voice_name"] == "Борис · Быстрый голос"
      assert bot["apply"]["state"] == "applied"
      row = Repo.get!(Instance, inst.id)
      assert {row.tts_model, row.tts_voice, row.settings_seq} == {"ruoc-tts-fast", "boris", inst.settings_seq}

      c = api(build_conn(), "/app/api/settings", post: %{changes: %{"tts_model" => nil, "tts_voice" => nil}})
      assert c.status == 200
      assert Repo.get!(Instance, inst.id).tts_model == nil
    end

    test "a voice of another model, a lone half or a music model is refused", %{conn: conn, inst: inst} do
      for changes <- [
            %{"tts_model" => "ruoc-tts-fast", "tts_voice" => "vera"},
            %{"tts_model" => "ruoc-tts-fast"},
            %{"tts_voice" => "alice"},
            %{"tts_model" => "ruoc-mureka", "tts_voice" => nil}
          ] do
        c = api(conn, "/app/api/settings", post: %{changes: changes})
        assert {c.status, error_type(c)} == {400, "invalid_setting"}, inspect(changes)
      end

      assert Repo.get!(Instance, inst.id).tts_model == nil
    end

    test "a superseded recording shows its mode and rejects both decisions", %{inst: inst} do
      job = song(inst, status: "superseded", reference_file_id: "voice", same_recording: true, same_lyrics: true)
      path = "/app/api/music/#{job.token}"
      assert %{"state" => "superseded", "mode" => "recording", "description" => nil,
               "same_recording" => true, "same_lyrics" => true} = Jason.decode!(api(build_conn(), path).resp_body)

      for action <- ["pay", "cancel"] do
        c = api(build_conn(), "#{path}/#{action}", post: %{})
        assert {c.status, error_type(c)} == {409, "music_superseded"}
      end
    end

    test "GET /music/:token: the bot's own song only", %{conn: conn, inst: inst} do
      job = song(inst)
      c = api(conn, "/app/api/music/#{job.token}")
      body = Jason.decode!(c.resp_body)
      assert body["state"] == "awaiting_owner" and body["price"] == "15 ₽" and body["description"] == "песня про кота"
      assert body["model_name"] == "Mureka"

      assert api(build_conn(), "/app/api/music/nope-#{job.token}").status == 404

      # Someone else's init data for this bot: not the owner.
      c = api(build_conn(), "/app/api/music/#{job.token}", user: 789)
      assert {c.status, error_type(c)} == {403, "not_owner"}
    end

    test "another bot's song is not found from this bot's panel", %{conn: conn} do
      other =
        Repo.insert!(%Instance{name: "other#{System.unique_integer([:positive])}", model: "m",
          workspace: "/tmp/other/workspace", telegram_token: "777:x", owner_telegram_id: 456, active: false})

      job = song(other)
      assert api(conn, "/app/api/music/#{job.token}").status == 404
      assert api(build_conn(), "/app/api/music/#{job.token}/pay", post: %{}).status == 404
      assert Repo.get!(Druzhok.Music.Job, job.id).status == "awaiting_owner"
    end

    test "pay needs init data under 10 min, then submits once", %{conn: conn, inst: inst, stub: stub} do
      job = song(inst)
      stale = F.build(123, @token, 456, auth_date: System.system_time(:second) - 11 * 60)
      c = api(conn, "/app/api/music/#{job.token}/pay", post: %{}, init: stale)
      assert {c.status, error_type(c)} == {401, "init_stale"}

      c = api(build_conn(), "/app/api/music/#{job.token}/pay", post: %{})
      assert c.status == 200
      assert Jason.decode!(c.resp_body)["state"] == "pending"
      assert [%{"max_kopecks" => 1500}] = Druzhok.RuocStub.calls(stub, "POST /v1/audio") |> Enum.map(& &1.params)

      c = api(build_conn(), "/app/api/music/#{job.token}/pay", post: %{})
      assert {c.status, error_type(c)} == {409, "music_not_awaiting"}
      assert length(Druzhok.RuocStub.calls(stub, "POST /v1/audio")) == 1
    end

    test "cancel ends it", %{conn: conn, inst: inst} do
      job = song(inst)
      c = api(conn, "/app/api/music/#{job.token}/cancel", post: %{})
      assert Jason.decode!(c.resp_body)["state"] == "cancelled"
    end
  end

  test "the page carries the Mini App policy" do
    conn = build_conn() |> put_req_header("x-druzhok-edge", @edge) |> get("/app/")
    assert conn.status == 200
    [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "frame-ancestors https://web.telegram.org"
    assert csp =~ "connect-src 'self' https://oldey.dev"
    assert csp =~ "script-src 'self' https://telegram.org"
    # Support attachments need the tma header, so they are shown from blob: URLs.
    assert csp =~ "img-src 'self' blob:;"
    # Voice samples play from the gateway's download host.
    assert csp =~ "media-src https://dl.oldey.dev;"
    assert conn.resp_body =~ "/app/assets/"
  end

  test "the committed page references bundle files that are committed" do
    static = Path.join([Application.app_dir(:druzhok_web, "priv"), "static", "app"])
    html = File.read!(Path.join(static, "index.html"))
    refs = Regex.scan(~r{/app/(assets/[^"]+)}, html, capture: :all_but_first) |> List.flatten()
    assert refs != []
    for ref <- refs, do: assert(File.regular?(Path.join(static, ref)), "#{ref} missing")

    [asset | _] = refs
    conn = build_conn() |> put_req_header("x-druzhok-edge", @edge) |> get("/app/" <> asset)
    assert conn.status == 200

    assert build_conn()
           |> put_req_header("x-druzhok-edge", @edge)
           |> get("/app/assets/..%2Findex.html")
           |> Map.get(:status) == 404
  end
end
