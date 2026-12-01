defmodule Druzhok.AudioStub do
  @moduledoc """
  ruoc's audio jobs on a `Druzhok.RuocStub`'s Bypass: `POST /v1/audio/quote`
  (7 kopecks per call unless set), `POST /v1/audio` (ids `job-1`, `job-2`…),
  `GET /v1/videos/:id` (completed unless set) and its `content/0`
  (`"AUDIO:<id>"`, `audio/mpeg`), `POST /v1/audio/references` (201, ids
  `aref_1`, `aref_2`…; recorded as `%{"raw" => body, "content_type" => …}`).

  `set/3` changes what comes next: `:quotes` and `:submits` are queues of
  `{status, body}` answers used before the defaults, `:status` a map of job id
  to a status (or a list of statuses, one per read, the last repeated; `{:http, code}`
  makes the read fail). `:references` is a queue like `:submits`.
  """

  alias Druzhok.RuocStub

  def start(%{bypass: bypass} = stub) do
    {:ok, state} = Agent.start(fn -> %{n: 0, refs: 0, quotes: [], submits: [], references: [], status: %{}, content: %{}} end)
    ExUnit.Callbacks.on_exit(fn -> if Process.alive?(state), do: Agent.stop(state) end)

    Bypass.stub(bypass, "POST", "/v1/audio/quote", fn conn ->
      conn = RuocStub.record(stub, "POST /v1/audio/quote", conn)

      case pop(state, :quotes) do
        nil -> RuocStub.reply(conn, 200, %{"kopecks" => 7})
        {status, body} -> RuocStub.reply(conn, status, body)
      end
    end)

    Bypass.stub(bypass, "POST", "/v1/audio/references", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      [type] = Plug.Conn.get_req_header(conn, "content-type")

      Agent.update(stub.calls, &[
        %{route: "POST /v1/audio/references", params: %{"raw" => raw, "content_type" => type}, headers: conn.req_headers,
          path: conn.request_path, query: conn.query_string} | &1])

      case pop(state, :references) do
        nil ->
          n = Agent.get_and_update(state, &{&1.refs + 1, %{&1 | refs: &1.refs + 1}})
          RuocStub.reply(conn, 201, %{"id" => "aref_#{n}", "expires_at" => "2026-12-01T20:00:00Z"})

        {status, body} ->
          RuocStub.reply(conn, status, body)
      end
    end)

    Bypass.stub(bypass, "POST", "/v1/audio", fn conn ->
      conn = RuocStub.record(stub, "POST /v1/audio", conn)

      case pop(state, :submits) do
        nil ->
          n = Agent.get_and_update(state, &{&1.n + 1, %{&1 | n: &1.n + 1}})
          RuocStub.reply(conn, 200, %{"id" => "job-#{n}", "status" => "pending"})

        {status, body} ->
          RuocStub.reply(conn, status, body)
      end
    end)

    Bypass.stub(bypass, "GET", "/v1/videos/:id", fn conn ->
      conn = RuocStub.record(stub, "GET /v1/videos/:id", conn)
      ["v1", "videos", id] = conn.path_info

      status =
        Agent.get_and_update(state, fn s ->
          case Map.get(s.status, id, "completed") do
            [one] -> {one, s}
            [first | rest] -> {first, %{s | status: Map.put(s.status, id, rest)}}
            one -> {one, s}
          end
        end)

      case status do
        # `{:http, code}`: the status read itself fails.
        {:http, code} ->
          RuocStub.reply(conn, code, %{"error" => %{"type" => "api_error", "message" => "down"}})

        status ->
          body = %{"id" => id, "status" => status}
          body = if status == "failed", do: Map.put(body, "error", "generation failed"), else: body
          RuocStub.reply(conn, 200, body)
      end
    end)

    Bypass.stub(bypass, "GET", "/v1/videos/:id/content/0", fn conn ->
      conn = RuocStub.record(stub, "GET /v1/videos/:id/content/0", conn)
      ["v1", "videos", id, "content", "0"] = conn.path_info

      case Agent.get(state, &Map.get(&1.content, id)) do
        {status, body} ->
          Plug.Conn.resp(conn, status, body)

        bytes ->
          conn
          |> Plug.Conn.put_resp_content_type("audio/mpeg", nil)
          |> Plug.Conn.resp(200, bytes || "AUDIO:#{id}")
      end
    end)

    Map.put(stub, :audio, state)
  end

  def set(%{audio: state}, key, value), do: Agent.update(state, &Map.put(&1, key, value))

  defp pop(state, key) do
    Agent.get_and_update(state, fn s ->
      case Map.get(s, key) do
        [first | rest] -> {first, Map.put(s, key, rest)}
        _ -> {nil, s}
      end
    end)
  end
end
