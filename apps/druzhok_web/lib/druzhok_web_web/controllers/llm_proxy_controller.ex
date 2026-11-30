defmodule DruzhokWebWeb.LlmProxyController do
  use DruzhokWebWeb, :controller
  alias DruzhokWebWeb.LlmProxy.Ruoc, as: RuocProxy
  require Logger

  # Every call is counted open until its last byte (`Druzhok.Inflight`): a
  # streamed reply runs in this process, and its usage row comes only after
  # the last chunk, so queue mode's drain asks the counter instead.
  def action(conn, opts) do
    ref = Druzhok.Inflight.enter(conn.assigns.instance.id)

    try do
      super(conn, opts)
    after
      Druzhok.Inflight.leave(ref)
    end
  end

  # Chat, search, transcription, speech, image generation (and edits) and embeddings are
  # served by ruoc-gateway with the bot's own account (`LlmProxy.Ruoc`). LlmAuth
  # guarantees `ruoc_api_key` is set.
  def chat_completions(conn, _params), do: RuocProxy.chat(conn, conn.assigns.instance)
  def images_models(conn, _params), do: RuocProxy.image_models(conn, conn.assigns.instance)
  def images_generations(conn, _params), do: RuocProxy.generate_image(conn, conn.assigns.instance)
  def images_edits(conn, _params), do: RuocProxy.edit_image(conn, conn.assigns.instance)

  def audio_transcriptions(conn, _params), do: RuocProxy.transcribe(conn, conn.assigns.instance)

  def audio_speech(conn, _params), do: RuocProxy.speech(conn, conn.assigns.instance)

  def firecrawl_search(conn, _params) do
    body = conn.body_params
    query = body["query"] || ""
    limit = Map.get(body, "limit", 5) |> normalize_limit()

    if query == "" do
      send_resp(conn, 400, Jason.encode!(%{success: false, error: "query is required"}))
    else
      RuocProxy.search(conn, conn.assigns.instance, query, limit)
    end
  end

  # hermes web_extract: Firecrawl `/v2/scrape {url, formats}`. Only markdown
  # is served, whatever `formats` asks; the page comes from ruoc `/v1/fetch`.
  def firecrawl_scrape(conn, _params) do
    url = conn.body_params["url"]

    if is_binary(url) and String.trim(url) != "" do
      RuocProxy.fetch(conn, conn.assigns.instance, String.trim(url))
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, Jason.encode!(%{success: false, error: "url is required"}))
    end
  end

  defp normalize_limit(limit) when is_integer(limit) and limit > 0 and limit <= 20, do: limit
  defp normalize_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {n, _} when n > 0 and n <= 20 -> n
      _ -> 5
    end
  end
  defp normalize_limit(_), do: 5

  def embeddings(conn, _params), do: RuocProxy.embeddings(conn, conn.assigns.instance)
end
