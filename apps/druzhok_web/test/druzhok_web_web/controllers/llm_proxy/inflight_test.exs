defmodule DruzhokWebWeb.LlmProxy.InflightTest do
  @moduledoc "Every proxy call counts as open for its bot until it ends (bot queue spec)."
  use DruzhokWebWeb.RuocProxyCase

  @body %{"model" => "ruoc-embed", "input" => "x"}

  test "the bot is busy while its call is upstream, and not after", %{
    conn: conn,
    bypass: bypass,
    instance: instance
  } do
    test = self()

    Bypass.expect_once(bypass, "POST", "/v1/embeddings", fn req ->
      send(test, {:during, Druzhok.Inflight.busy?(instance.id)})
      gateway_reply(req, 200, %{"data" => [], "usage" => %{"prompt_tokens" => 1}})
    end)

    refute Druzhok.Inflight.busy?(instance.id)
    conn = post(conn, "/v1/embeddings", @body)
    assert conn.status == 200
    assert_receive {:during, true}
    refute Druzhok.Inflight.busy?(instance.id)
  end

  test "a call that fails upstream is not left open", %{
    conn: conn,
    bypass: bypass,
    instance: instance
  } do
    Bypass.down(bypass)
    conn = post(conn, "/v1/embeddings", @body)
    assert conn.status == 502
    refute Druzhok.Inflight.busy?(instance.id)
  end
end
