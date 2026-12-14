defmodule Druzhok.Reminders.GateTest do
  # async: false: the ruoc stub sets app env.
  use ExUnit.Case, async: false

  alias Druzhok.Reminders.Gate
  alias Druzhok.RuocStub

  @plain %{
    text: "Позвонить маме",
    user_request: "напомни завтра в 9 позвонить маме",
    turn_text: ""
  }

  defp f(fields), do: Map.merge(@plain, fields)
  defp reply(status, body), do: fn _body, _timeout -> {:ok, status, body} end

  describe "precheck/1: caps in code points" do
    test "text 1..1000, user_request 1..4000 and not blank, turn_text up to 8000" do
      assert Gate.precheck(@plain) == :ok
      assert Gate.precheck(f(%{text: "  "})) == {:error, :text_empty}
      # Cyrillic and a 4-byte character count one each.
      assert Gate.precheck(f(%{text: String.duplicate("я", 1000)})) == :ok
      assert Gate.precheck(f(%{text: String.duplicate("я", 1001)})) == {:error, :text_too_long}
      assert Gate.precheck(f(%{text: String.duplicate("😀", 1000)})) == :ok
      assert Gate.precheck(f(%{user_request: ""})) == {:error, :request_empty}
      assert Gate.precheck(f(%{user_request: " \n "})) == {:error, :request_empty}
      assert Gate.precheck(f(%{user_request: String.duplicate("а", 4000)})) == :ok

      assert Gate.precheck(f(%{user_request: String.duplicate("а", 4001)})) ==
               {:error, :request_too_long}

      assert Gate.precheck(f(%{turn_text: String.duplicate("а", 8000)})) == :ok

      assert Gate.precheck(f(%{turn_text: String.duplicate("а", 8001)})) ==
               {:error, :turn_too_long}
    end
  end

  describe "precheck/1: request words and URLs only refuse" do
    test "stems in each field, any case, ё as е" do
      assert Gate.precheck(f(%{text: "Проверь почту"})) == {:error, {:stem, :text}}

      assert Gate.precheck(f(%{user_request: "каждое утро присылай ПОГОДУ"})) ==
               {:error, {:stem, :user_request}}

      assert Gate.precheck(f(%{turn_text: "и пришли отчёт"})) == {:error, {:stem, :turn_text}}

      assert Gate.precheck(f(%{user_request: "send me the news at 8"})) ==
               {:error, {:stem, :user_request}}

      assert Gate.precheck(f(%{user_request: "Look up the price of gold"})) ==
               {:error, {:stem, :user_request}}

      assert Gate.precheck(f(%{text: "Сводка за день"})) == {:error, {:stem, :text}}
      assert Gate.precheck(f(%{text: "Курс доллара"})) == {:error, {:stem, :text}}
      assert Gate.precheck(f(%{text: "Summarize the week"})) == {:error, {:stem, :text}}
    end

    test "every spec stem is in the list" do
      for s <-
            ~w(проверь найди узнай посчитай собери сравни отчет сводк курс погод новост check find collect report summar weather news price) ++
              ["look up"],
          do: assert(s in Gate.stems(), s)
    end

    test "a URL in the text" do
      for t <- [
            "Открой https://example.com",
            "www.example.com",
            "зайди на t.me/channel",
            "HTTP://X.RU"
          ],
          do: assert(Gate.precheck(f(%{text: t})) == {:error, :url}, t)
    end
  end

  describe "check/2: only an exact 200 fixed passes" do
    test "fixed passes, with p_fixed" do
      assert Gate.check(@plain, classify: reply(200, %{"verdict" => "fixed", "p_fixed" => 0.97})) ==
               {:ok, 0.97}
    end

    test "task, odd verdicts, every other status and errors refuse" do
      assert Gate.check(@plain, classify: reply(200, %{"verdict" => "task", "p_fixed" => 0.4})) ==
               {:error, {:task, 0.4}}

      for body <- [
            %{"verdict" => "FIXED"},
            %{"verdict" => "maybe"},
            %{},
            "fixed",
            [%{"verdict" => "fixed"}]
          ],
          do:
            assert(
              Gate.check(@plain, classify: reply(200, body)) == {:error, :bad_reply},
              inspect(body)
            )

      for status <- [201, 400, 401, 429, 500, 502, 503],
          do:
            assert(
              Gate.check(@plain, classify: reply(status, %{"verdict" => "fixed"})) ==
                {:error, {:http, status}}
            )

      assert Gate.check(@plain,
               classify: fn _, _ ->
                 {:error, {:transport, %Mint.TransportError{reason: :econnrefused}}}
               end
             ) ==
               {:error, {:transport, %Mint.TransportError{reason: :econnrefused}}}

      assert Gate.check(@plain,
               classify: fn _, _ -> {:error, "RUOC_PARTNER_TOKEN is not set"} end
             ) ==
               {:error, :not_configured}

      assert Gate.check(@plain, classify: fn _, _ -> raise "boom" end) == {:error, :bad_reply}
      assert Gate.check(@plain, classify: fn _, _ -> :what end) == {:error, :bad_reply}
    end

    test "a slow classifier is a timeout, and the call is cut there" do
      started = System.monotonic_time(:millisecond)

      assert Gate.check(@plain, timeout_ms: 100, classify: fn _, _ -> Process.sleep(2_000) end) ==
               {:error, :timeout}

      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    test "a pre-check refusal never calls" do
      me = self()
      fun = fn _, _ -> send(me, :called) end
      assert Gate.check(f(%{text: "Проверь почту"}), classify: fun) == {:error, {:stem, :text}}
      refute_received :called
    end
  end

  describe "the real call to ruoc-gateway" do
    setup do
      %{stub: RuocStub.start(routes: false)}
    end

    test "POST /partner/classify/reminder with the partner token and the three fields", %{
      stub: stub
    } do
      me = self()

      Bypass.expect_once(stub.bypass, "POST", "/partner/classify/reminder", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(me, {:call, Plug.Conn.get_req_header(conn, "authorization"), Jason.decode!(raw)})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          ~s({"verdict":"fixed","p_fixed":0.95,"model":"typesafe/jev-1.14-20261014"})
        )
      end)

      assert Gate.check(@plain) == {:ok, 0.95}
      assert_received {:call, ["Bearer " <> token], body}
      assert token == RuocStub.partner_token()

      assert body == %{
               "user_request" => @plain.user_request,
               "turn_text" => "",
               "text" => @plain.text
             }
    end

    test "a 502 classifier_unavailable and a 429 refuse", %{stub: stub} do
      Bypass.expect_once(stub.bypass, "POST", "/partner/classify/reminder", fn conn ->
        Plug.Conn.resp(
          conn,
          502,
          ~s({"error":{"type":"classifier_unavailable","message":"timeout"}})
        )
      end)

      assert Gate.check(@plain) == {:error, {:http, 502}}

      Bypass.expect_once(stub.bypass, "POST", "/partner/classify/reminder", fn conn ->
        Plug.Conn.resp(conn, 429, ~s({"error":{"type":"rate_limit_error"}}))
      end)

      assert Gate.check(@plain) == {:error, {:http, 429}}
    end

    test "an unparsable 200 refuses", %{stub: stub} do
      Bypass.expect_once(stub.bypass, "POST", "/partner/classify/reminder", fn conn ->
        Plug.Conn.resp(conn, 200, "<html>fixed</html>")
      end)

      assert Gate.check(@plain) == {:error, :bad_reply}
    end

    test "a slow gateway is a timeout" do
      Application.put_env(:druzhok, :reminder_gate_timeout_ms, 150)
      # A server that takes the request and never answers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      holder =
        spawn(fn ->
          {:ok, sock} = :gen_tcp.accept(listen)
          _ = :gen_tcp.recv(sock, 0)
          Process.sleep(:infinity)
        end)

      prev = Application.get_env(:druzhok, :ruoc_url)
      Application.put_env(:druzhok, :ruoc_url, "http://127.0.0.1:#{port}")

      on_exit(fn ->
        Application.delete_env(:druzhok, :reminder_gate_timeout_ms)
        Process.exit(holder, :kill)
        :gen_tcp.close(listen)
        Application.put_env(:druzhok, :ruoc_url, prev)
      end)

      started = System.monotonic_time(:millisecond)
      assert Gate.check(@plain) == {:error, :timeout}
      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    test "the gateway down refuses", %{stub: stub} do
      Bypass.down(stub.bypass)
      assert {:error, {:transport, _}} = Gate.check(@plain)
    end
  end

  test "describe/1 names classes only" do
    assert Gate.describe({:stem, :text}) == "stem_in_text"
    assert Gate.describe({:task, 0.3}) == "task p_fixed=0.3"
    assert Gate.describe({:http, 502}) == "http_502"
    assert Gate.describe(:timeout) == "timeout"
  end
end
