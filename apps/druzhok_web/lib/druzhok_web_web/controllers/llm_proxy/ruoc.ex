defmodule DruzhokWebWeb.LlmProxy.Ruoc do
  @moduledoc """
  The ruoc-gateway path of the LLM proxy: chat, web search, page fetch,
  embeddings, transcription, speech and image generation and edits for a bot
  that has a `ruoc_api_key`.

  Money lives in ruoc-gateway. Nothing here checks a budget or computes a
  cost; a 402 from the gateway, or a windowed plan's 429 `usage_limit_reached`,
  is relayed to the bot as the answer. What
  stays on this side is the two dialects hermes speaks that the gateway does
  not — Firecrawl-shaped search and OpenAI multipart audio — and the usage
  rows (tokens, previews) the idle check reads.

  Every response carries the gateway's `X-Ruoc-Request-Id`, and every call
  logs it with the bot name, so a disputed charge is traceable in the ruoc
  console.
  """

  import Plug.Conn
  require Logger

  alias Druzhok.{Ruoc, Speech}
  alias Druzhok.Ruoc.{Audio, Client}
  alias Druzhok.Speech.Jobs, as: SpeechJobs
  alias Druzhok.Usage
  alias DruzhokWebWeb.LlmFormat
  alias DruzhokWebWeb.LlmProxy.{AuxShapes, BalanceNotice}

  @request_id_header "x-ruoc-request-id"
  @search_max_results 10
  @no_usage %{prompt_tokens: 0, completion_tokens: 0}
  # A render takes tens of seconds; ruoc gives the provider 180 s.
  @image_timeout 190_000
  # A page read: ruoc allows the fetcher 45 s.
  @fetch_timeout 50_000
  # The refusal of a windowed plan whose window is spent (ruoc's funding.go).
  @usage_limit_type "usage_limit_reached"

  # --- Chat -------------------------------------------------------------------

  def chat(conn, instance) do
    body = prepare_chat_body(conn.body_params)
    model = body["model"] || instance.model
    started_at = System.monotonic_time(:millisecond)

    if body["stream"] == true,
      do: stream_chat(conn, instance, body, model, started_at),
      else: sync_chat(conn, instance, body, model, started_at)
  end

  # Only image stripping survives from the OpenRouter path: the gateway
  # forwards the body verbatim, and the reasoning/mimo workarounds were for
  # models the ruoc catalog does not carry.
  defp prepare_chat_body(body) do
    case Ruoc.find_model(body["model"] || "") do
      %{capabilities: %{"attachment" => true}} -> body
      _ -> Map.update(body, "messages", [], &LlmFormat.strip_images/1)
    end
  end

  defp sync_chat(conn, instance, body, model, started_at) do
    case plan_refusal(Client.post("/v1/chat/completions", instance.ruoc_api_key, Jason.encode!(body))) do
      {:plan_refused, status, headers, resp_body} ->
        request_id = request_id(headers)
        Druzhok.Cabinet.out_of_money(instance.id)

        if AuxShapes.aux?(body) do
          log(instance, "chat", request_id, started_at, "HTTP #{status} (auxiliary call)")

          conn
          |> relay_headers(headers, request_id)
          |> send_resp(status, resp_body)
        else
          log(instance, "chat", request_id, started_at, "HTTP #{status} -> balance notice")

          conn
          |> relay_headers(headers, request_id)
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(BalanceNotice.completion(instance, model)))
        end

      {:ok, status, headers, resp_body} ->
        request_id = request_id(headers)

        if status == 200 do
          decoded = Jason.decode!(resp_body)
          preview = get_in(decoded, ["choices", Access.at(0), "message", "content"])
          meter(instance, "chat", model, LlmFormat.extract_usage(decoded), started_at, body, preview, request_id)
        else
          log(instance, "chat", request_id, started_at, "HTTP #{status}")
        end

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(status, resp_body)

      {:error, reason} ->
        Logger.error("[ruoc] #{instance.name} chat unreachable: #{inspect(reason)}")
        json_error(conn, 502, "ruoc-gateway unavailable", "api_error")
    end
  end

  # The response is only committed once the gateway's status is known, so a
  # 429 on a streaming request reaches the bot as that status with the
  # gateway's own envelope, not as an empty 200 event stream. A plan's refusal
  # becomes the balance notice as a one-chunk stream (see BalanceNotice),
  # except on an auxiliary call (AuxShapes).
  defp stream_chat(conn, instance, body, model, started_at) do
    request = Client.build(:post, "/v1/chat/completions", instance.ruoc_api_key, Jason.encode!(body))
    # A plan's refusal of one of hermes's auxiliary calls stays as it is (AuxShapes).
    aux? = AuxShapes.aux?(body)
    usage_ref = make_ref()
    Process.put(usage_ref, @no_usage)

    acc0 = %{conn: conn, status: nil, headers: [], error_body: ""}

    result =
      Finch.stream(
        request,
        Druzhok.Finch,
        acc0,
        fn
          {:status, status}, acc ->
            %{acc | status: status}

          {:headers, headers}, %{status: 200} = acc ->
            conn =
              acc.conn
              |> relay_headers(headers, request_id(headers))
              |> put_resp_header("cache-control", "no-cache")
              |> send_chunked(200)

            %{acc | conn: conn, headers: headers}

          {:headers, headers}, acc ->
            %{acc | headers: headers}

          {:data, data}, %{status: 200} = acc ->
            for line <- String.split(data, "\n"), String.starts_with?(line, "data: ") do
              json = String.trim_leading(line, "data: ")

              if json != "[DONE]" do
                case Jason.decode(json) do
                  {:ok, %{"usage" => usage}} when is_map(usage) ->
                    Process.put(usage_ref, LlmFormat.extract_usage(%{"usage" => usage}))

                  _ ->
                    :ok
                end
              end
            end

            %{acc | conn: chunk_raw(acc.conn, data)}

          {:data, data}, acc ->
            %{acc | error_body: acc.error_body <> data}
        end,
        receive_timeout: Client.receive_timeout()
      )

    case result do
      {:ok, %{status: 200} = acc} ->
        meter(instance, "chat", model, Process.get(usage_ref), started_at, body, nil, request_id(acc.headers))
        acc.conn

      {:ok, %{status: status} = acc} when is_integer(status) ->
        request_id = request_id(acc.headers)
        refused? = plan_refused?(status, acc.error_body)
        if refused?, do: Druzhok.Cabinet.out_of_money(instance.id)

        if refused? and not aux? do
          log(instance, "chat", request_id, started_at, "HTTP #{status} -> balance notice")

          acc.conn
          |> relay_headers(acc.headers, request_id)
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache")
          |> send_resp(200, BalanceNotice.sse(instance, model))
        else
          log(instance, "chat", request_id, started_at, "HTTP #{status}")

          acc.conn
          |> relay_headers(acc.headers, request_id)
          |> send_resp(status, acc.error_body)
        end

      {:error, reason, %{status: 200} = acc} ->
        Logger.error("[ruoc] #{instance.name} chat stream cut: #{inspect(reason)}")
        meter(instance, "chat", model, Process.get(usage_ref), started_at, body, nil, request_id(acc.headers))
        acc.conn

      {:error, reason, acc} ->
        Logger.error("[ruoc] #{instance.name} chat unreachable: #{inspect(reason)}")
        json_error(acc.conn, 502, "ruoc-gateway unavailable", "api_error")
    end
  end

  defp chunk_raw(conn, data) do
    case Plug.Conn.chunk(conn, data) do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  # --- Search -----------------------------------------------------------------

  @doc "Firecrawl `{query, limit}` in, `{success, data: {web: [...]}}` out, over ruoc `/v1/search`."
  def search(conn, instance, query, limit) do
    started_at = System.monotonic_time(:millisecond)
    payload = %{"query" => query, "max_results" => min(limit, @search_max_results)}

    case plan_refusal(Client.post("/v1/search", instance.ruoc_api_key, Jason.encode!(payload))) do
      {:ok, 200, headers, resp_body} ->
        request_id = request_id(headers)
        results = resp_body |> Jason.decode!() |> Map.get("results", []) |> to_firecrawl()
        titles = Enum.map_join(results, " | ", & &1["title"])
        meter(instance, "search", "ruoc-search", @no_usage, started_at, nil, titles, request_id, query)

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(200, Jason.encode!(%{success: true, data: %{web: results}}))

      # ruoc's own refusal text may speak of a balance; the model relays it.
      {:plan_refused, status, headers, _resp_body} ->
        request_id = request_id(headers)
        tell_owner_of_limit(instance, status)
        log(instance, "search", request_id, started_at, "HTTP #{status} -> balance notice")

        conn
        |> relay_headers(headers, request_id)
        |> put_resp_content_type("application/json")
        |> send_resp(402, Jason.encode!(%{success: false, error: BalanceNotice.text(instance)}))

      {:ok, status, headers, resp_body} ->
        request_id = request_id(headers)
        log(instance, "search", request_id, started_at, "HTTP #{status}")

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(status, Jason.encode!(%{success: false, error: error_message(resp_body, "upstream error")}))

      {:error, reason} ->
        Logger.error("[ruoc] #{instance.name} search unreachable: #{inspect(reason)}")

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(502, Jason.encode!(%{success: false, error: "search provider unavailable"}))
    end
  end

  defp to_firecrawl(results) do
    results
    |> Enum.with_index(1)
    |> Enum.map(fn {r, pos} ->
      %{"title" => r["title"] || "", "url" => r["url"] || "", "description" => r["content"] || "", "position" => pos}
    end)
  end

  # --- Page fetch ---------------------------------------------------------------

  @doc """
  Firecrawl `/v2/scrape` in, `{success, data: {markdown, metadata}}` out, over
  ruoc `POST /v1/fetch`, which routes back to this node's `/internal/fetch`
  for the actual read. A plan's refusal is a 402 with the localized balance
  notice; every other refusal keeps ruoc's status and message so the SDK
  raises and hermes records a per-URL error.
  """
  def fetch(conn, instance, url) do
    started_at = System.monotonic_time(:millisecond)

    case plan_refusal(Client.post("/v1/fetch", instance.ruoc_api_key, Jason.encode!(%{"url" => url}), receive_timeout: @fetch_timeout)) do
      {:ok, 200, headers, resp_body} ->
        request_id = request_id(headers)
        page = Jason.decode!(resp_body)
        title = page["title"] || ""
        meter(instance, "fetch", "ruoc-fetch", @no_usage, started_at, nil, title, request_id, url)

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(200, Jason.encode!(%{
          success: true,
          data: %{
            markdown: page["markdown"] || "",
            metadata: %{title: title, sourceURL: page["final_url"] || url, statusCode: page["status_code"] || 200, url: url}
          }
        }))

      {:plan_refused, status, headers, _resp_body} ->
        request_id = request_id(headers)
        tell_owner_of_limit(instance, status)
        log(instance, "fetch", request_id, started_at, "HTTP #{status} -> balance notice")

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(402, Jason.encode!(%{success: false, error: BalanceNotice.text(instance)}))

      {:ok, status, headers, resp_body} ->
        request_id = request_id(headers)
        log(instance, "fetch", request_id, started_at, "HTTP #{status}")

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(status, Jason.encode!(%{success: false, error: error_message(resp_body, "upstream error")}))

      {:error, reason} ->
        Logger.error("[ruoc] #{instance.name} fetch unreachable: #{inspect(reason)}")

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(502, Jason.encode!(%{success: false, error: "fetch provider unavailable"}))
    end
  end

  # --- Embeddings ------------------------------------------------------------

  @embed_timeout 30_000
  # ruoc's own limits, checked here so an oversized batch never costs a round trip.
  @embed_max_texts 64
  @embed_max_chars 8_000

  @doc """
  OpenAI `embeddings` in and out, over ruoc `POST /v1/embeddings`. Only
  `model` and `input` travel; the answer comes back unchanged, including a
  402, which Mnemosyne treats as a permanent failure for that batch and
  falls back to FTS recall.
  """
  def embeddings(conn, instance) do
    body = conn.body_params
    started_at = System.monotonic_time(:millisecond)

    case embed_input(body["input"]) do
      :error ->
        json_error(conn, 400, "input must be a non-empty string or list of strings", "invalid_request_error")

      {:error, :too_many_texts} ->
        json_error(conn, 413, "input may hold at most #{@embed_max_texts} texts", "invalid_request_error")

      {:error, :text_too_long} ->
        json_error(conn, 413, "each text may be at most #{@embed_max_chars} characters", "invalid_request_error")

      {:ok, input} ->
        request = %{"model" => body["model"] || "ruoc-embed", "input" => input}

        case Client.post("/v1/embeddings", instance.ruoc_api_key, Jason.encode!(request), receive_timeout: @embed_timeout) do
          {:ok, 200, headers, resp_body} ->
            request_id = request_id(headers)
            meter(instance, "embedding", request["model"], usage_of(resp_body), started_at, nil, nil, request_id, preview_of(input))

            conn |> relay_headers(headers, request_id) |> send_resp(200, resp_body)

          {:ok, status, headers, resp_body} ->
            request_id = request_id(headers)
            log(instance, "embedding", request_id, started_at, "HTTP #{status}")
            conn |> relay_headers(headers, request_id) |> send_resp(status, resp_body)

          {:error, reason} ->
            Logger.error("[ruoc] #{instance.name} embeddings unreachable: #{inspect(reason)}")
            json_error(conn, 502, "embeddings provider unavailable", "server_error")
        end
    end
  end

  defp embed_input(input) when is_binary(input) and input != "", do: embed_limits(input, [input])

  defp embed_input([_ | _] = input) do
    if Enum.all?(input, &is_binary/1), do: embed_limits(input, input), else: :error
  end

  defp embed_input(_), do: :error

  defp embed_limits(input, texts) do
    cond do
      length(texts) > @embed_max_texts -> {:error, :too_many_texts}
      Enum.any?(texts, &(String.length(&1) > @embed_max_chars)) -> {:error, :text_too_long}
      true -> {:ok, input}
    end
  end

  defp preview_of(input) when is_binary(input), do: String.slice(input, 0, 200)
  defp preview_of([first | _]), do: String.slice(first, 0, 200)

  defp usage_of(resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"usage" => %{"prompt_tokens" => n}}} when is_integer(n) -> %{prompt_tokens: n, completion_tokens: 0}
      _ -> @no_usage
    end
  end

  # --- Images -----------------------------------------------------------------

  @doc """
  The bot's image catalogue, unchanged from ruoc, including `edits` and any
  optional reference limits. Hermes reads it before issuing group photo labels. This is a lookup,
  not a generation: no usage row or plan-refusal remapping.
  """
  def image_models(conn, instance) do
    started_at = System.monotonic_time(:millisecond)

    case Client.get("/v1/images/models", instance.ruoc_api_key) do
      {:ok, status, headers, body} ->
        request_id = request_id(headers)
        log(instance, "image_models", request_id, started_at, "HTTP #{status}")

        conn =
          conn
          |> relay_headers(headers, request_id)
          |> put_resp_content_type("application/json")

        if status == 200 do
          send_resp(conn, 200, body)
        else
          case Jason.decode(body) do
            {:ok, %{"error" => %{"message" => message, "type" => type}}}
            when is_binary(message) and is_binary(type) ->
              send_resp(conn, status, body)

            _ ->
              json_error(conn, status, "Image catalogue unavailable", "api_error")
          end
        end

      {:error, reason} ->
        Logger.error("[ruoc] #{instance.name} image catalogue unreachable: #{inspect(reason)}")
        json_error(conn, 502, "Image catalogue unavailable", "api_error")
    end
  end

  @doc """
  OpenAI `images/generations` in, `{data: [{b64_json}]}` out, over ruoc
  `POST /v1/images`. The client's `model` is ignored (hermes sends OpenAI
  ids); the bot's `image_gen_model` names a ruoc catalogue entry, nil meaning
  ruoc's default. The requested `size` is passed on.
  """
  def generate_image(conn, instance) do
    started_at = System.monotonic_time(:millisecond)
    prompt = conn.body_params["prompt"] || ""

    payload =
      %{"prompt" => prompt}
      |> put_present("model", instance.image_gen_model)
      |> put_present("size", conn.body_params["size"])

    render_image(conn, instance, payload, prompt, started_at)
  end

  @doc """
  OpenAI `images/edits` in (multipart `image` / `image[]` files, as the
  OpenAI SDK sends them), `{data: [{b64_json}]}` out, over ruoc
  `POST /v1/images` with the pictures as data URIs and the requested `size`.
  This is how a bot draws from the user's own photo ("me with this haircut").

  Only some ruoc models take reference pictures, and ruoc refuses the rest,
  so the model is the bot's `image_gen_model` when its catalogue entry says
  `edits`, else the first model that does. If the catalogue cannot be read,
  the bot's model is sent as is and ruoc decides.
  """
  def edit_image(conn, instance) do
    started_at = System.monotonic_time(:millisecond)
    params = conn.body_params
    prompt = params["prompt"] || ""

    with :ok <- no_mask(params),
         {:ok, [_ | _] = images} <- reference_images(params),
         {:ok, model} <- edit_model(instance) do
      payload =
        %{"prompt" => prompt, "images" => images}
        |> put_present("model", model)
        |> put_present("size", params["size"])

      render_image(conn, instance, payload, prompt, started_at)
    else
      {:ok, []} ->
        json_error(conn, 400, "an edit needs at least one image", "invalid_request_error")

      {:error, message} ->
        json_error(conn, 400, message, "invalid_request_error")
    end
  end

  defp put_present(map, _key, value) when value in [nil, ""], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A mask is refused rather than ignored: an edit that ignores it is not
  # the edit that was asked for.
  defp no_mask(%{"mask" => mask}) when mask not in [nil, ""],
    do: {:error, "masks are not supported"}

  defp no_mask(_params), do: :ok

  # The pictures of an edit as data URIs, in the order sent (hermes puts the
  # user's photo first). Plug puts a single `image` file in as an upload and
  # `image[]` files in as a list, both under "image".
  defp reference_images(params) do
    uploads = List.wrap(params["image"])

    Enum.reduce_while(uploads, {:ok, []}, fn
      %Plug.Upload{path: path, content_type: type}, {:ok, acc} ->
        case File.read(path) do
          {:ok, data} -> {:cont, {:ok, [data_uri(data, type) | acc]}}
          {:error, _} -> {:halt, {:error, "unreadable image"}}
        end

      _other, _acc ->
        {:halt, {:error, "image must be a file"}}
    end)
    |> case do
      {:ok, uris} -> {:ok, Enum.reverse(uris)}
      error -> error
    end
  end

  defp data_uri(data, declared_type) do
    "data:" <> image_mime(data, declared_type) <> ";base64," <> Base.encode64(data)
  end

  # The bytes decide; the SDK often labels a file application/octet-stream.
  defp image_mime(<<0x89, "PNG", _::binary>>, _), do: "image/png"
  defp image_mime(<<0xFF, 0xD8, 0xFF, _::binary>>, _), do: "image/jpeg"
  defp image_mime(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>, _), do: "image/webp"
  defp image_mime(<<"GIF8", _::binary>>, _), do: "image/gif"
  defp image_mime(_, "image/" <> _ = type), do: type
  defp image_mime(_, _), do: "image/png"

  # `{:ok, model_or_nil}`, or an error when the catalogue has no model that
  # takes pictures. Read with the bot's own key, so it is the list this
  # account is offered.
  defp edit_model(instance) do
    with {:ok, 200, _headers, body} <- Client.get("/v1/images/models", instance.ruoc_api_key),
         {:ok, %{"models" => models}} when is_list(models) <- Jason.decode(body) do
      editors = for %{"id" => id, "edits" => true} <- models, do: id

      cond do
        instance.image_gen_model in editors ->
          {:ok, instance.image_gen_model}

        editors == [] ->
          {:error,
           "no image model can edit pictures right now; draw from a text description instead"}

        true ->
          {:ok, hd(editors)}
      end
    else
      _ -> {:ok, instance.image_gen_model}
    end
  end

  # One picture from ruoc's `POST /v1/images`, written back in OpenAI's shape.
  # A plan's refusal is a 402 carrying the localized balance notice, so
  # hermes's tool error reaches the tenant in the bot's language.
  defp render_image(conn, instance, payload, prompt, started_at) do
    case plan_refusal(
           Client.post("/v1/images", instance.ruoc_api_key, Jason.encode!(payload),
             receive_timeout: @image_timeout
           )
         ) do
      {:ok, 200, headers, resp_body} ->
        request_id = request_id(headers)
        %{"model" => model, "image" => %{"b64" => b64}} = Jason.decode!(resp_body)
        meter(instance, "image_gen", model, @no_usage, started_at, nil, nil, request_id, prompt)

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(
          200,
          Jason.encode!(%{"created" => System.os_time(:second), "data" => [%{"b64_json" => b64}]})
        )

      {:plan_refused, status, headers, _resp_body} ->
        request_id = request_id(headers)
        tell_owner_of_limit(instance, status)
        log(instance, "image_gen", request_id, started_at, "HTTP #{status} -> balance notice")

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(
          402,
          Jason.encode!(%{
            error: %{message: BalanceNotice.text(instance), type: "insufficient_quota"}
          })
        )

      {:ok, status, headers, resp_body} ->
        request_id = request_id(headers)
        log(instance, "image_gen", request_id, started_at, "HTTP #{status}")

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(status, resp_body)

      {:error, reason} ->
        Logger.error("[ruoc] #{instance.name} image unreachable: #{inspect(reason)}")
        json_error(conn, 502, "Image generation provider unavailable", "server_error")
    end
  end

  # --- Transcription ----------------------------------------------------------

  @doc """
  OpenAI multipart `file` in, `{text}` (or plain text) out, over ruoc
  `/v1/transcribe`. A 402 is relayed as it came; a spent window becomes a 402
  with the localized balance notice, so hermes's client does not retry it.
  """
  def transcribe(conn, instance) do
    started_at = System.monotonic_time(:millisecond)
    params = conn.body_params

    with %Plug.Upload{path: path, filename: filename} <- params["file"],
         {:ok, format} <- audio_format(filename) do
      payload = %{"audio" => path |> File.read!() |> Base.encode64(), "format" => format}

      case Client.post("/v1/transcribe", instance.ruoc_api_key, Jason.encode!(payload)) do
        {:ok, 200, headers, resp_body} ->
          request_id = request_id(headers)
          text = resp_body |> Jason.decode!() |> Map.get("text", "") |> to_string() |> String.trim()
          meter(instance, "audio", "ruoc-transcribe", @no_usage, started_at, nil, text, request_id)

          conn
          |> relay_headers(headers, request_id)
          |> send_transcription(text, params["response_format"])

        {:ok, status, headers, resp_body} ->
          request_id = request_id(headers)

          if usage_limit?(status, resp_body) do
            tell_owner_of_limit(instance, status)
            log(instance, "audio", request_id, started_at, "HTTP #{status} -> balance notice")

            conn
            |> relay_headers(headers, request_id)
            |> send_resp(402, Jason.encode!(%{error: %{message: BalanceNotice.text(instance), type: "insufficient_quota"}}))
          else
            log(instance, "audio", request_id, started_at, "HTTP #{status}")

            conn
            |> relay_headers(headers, request_id)
            |> send_resp(status, resp_body)
          end

        {:error, reason} ->
          Logger.error("[ruoc] #{instance.name} transcribe unreachable: #{inspect(reason)}")
          json_error(conn, 502, "ruoc-gateway unavailable", "api_error")
      end
    else
      {:error, :unsupported_format} ->
        json_error(conn, 400, "unsupported audio format (wav, mp3 or ogg)", "invalid_request_error")

      _ ->
        json_error(conn, 400, "No audio file provided", "invalid_request_error")
    end
  end

  # Telegram voice notes are ogg/opus; the gateway accepts exactly these three.
  defp audio_format(filename) do
    case filename |> to_string() |> Path.extname() |> String.downcase() |> String.trim_leading(".") do
      ext when ext in ["ogg", "oga", "opus"] -> {:ok, "ogg"}
      ext when ext in ["mp3", "mpga", "mpeg"] -> {:ok, "mp3"}
      "wav" -> {:ok, "wav"}
      _ -> {:error, :unsupported_format}
    end
  end

  defp send_transcription(conn, text, format) when format in ["text", "srt", "vtt"] do
    conn |> put_resp_content_type("text/plain") |> send_resp(200, text)
  end

  defp send_transcription(conn, text, _format) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(%{text: text}))
  end

  # --- Speech -----------------------------------------------------------------

  @doc """
  OpenAI `audio/speech` in, audio bytes out, over ruoc's audio jobs under the
  bot's own key (spec `docs/superpowers/specs/2026-11-30-voice-music-design.md`, «Speech proxy»). The model and voice are
  the bot's choice or the default (`Druzhok.Speech.pair/2`), never hermes's
  fields; `instructions` and `speed` reach a model that takes them. A text the
  model cannot take in one job is spoken in pieces, one job after another, and
  the mp3 bytes are joined.

  Each piece is quoted, submitted at that price (a `price_changed` re-quotes
  once here) and polled every second for up to 90 s. A retry of the same
  request (hermes's `x-idempotency-key`) resumes what the first attempt bought
  (`Druzhok.Speech.Jobs`) and never submits a piece twice; every error after
  a submit says `x-should-retry: false`, so hermes's client does not retry it.
  Before any submit a plan's refusal is answered as transcription's is.
  """
  @speech_max_chars 8_000

  def speech(conn, instance) do
    started_at = System.monotonic_time(:millisecond)
    params = conn.body_params
    input = params["input"]

    cond do
      not is_binary(input) or String.trim(input) == "" ->
        json_error(conn, 400, "input is required", "invalid_request_error")

      # hermes cuts at 4096 for its OpenAI provider; this bounds a call's cost and time.
      String.length(input) > @speech_max_chars ->
        json_error(conn, 400, "input is longer than #{@speech_max_chars} characters", "invalid_request_error")

      true ->
        catalog = Ruoc.audio_models()

        case Speech.pair(instance, catalog) do
          :none ->
            json_error(conn, 503, "Text-to-speech not configured", "server_error")

          {:ok, pair} ->
            key = idempotency_key(conn, params)

            SpeechJobs.run(instance.id, key, fn stored ->
              pieces = stored || plan_pieces(input, params, pair)
              id = {instance.id, key}
              SpeechJobs.put(id, pieces)

              replay? = pieces != [] and Enum.all?(pieces, &is_binary(&1.bytes))

              case speak(instance, id, pieces) do
                {:ok, pieces} when replay? ->
                  log(instance, "tts", nil, started_at, "replayed from an earlier attempt")

                  conn
                  |> put_resp_header(@request_id_header, Enum.map_join(pieces, ",", & &1.job))
                  |> put_resp_content_type(hd(pieces).type, nil)
                  |> send_resp(200, Enum.map(pieces, & &1.bytes))

                {:ok, pieces} ->
                  chars = pieces |> Enum.map(&Speech.chars(&1.req["text"])) |> Enum.sum()
                  ids = Enum.map_join(pieces, ",", & &1.job)
                  usage = %{prompt_tokens: chars, completion_tokens: 0}
                  meter(instance, "tts", hd(pieces).req["model"], usage, started_at, nil, nil, ids, String.slice(input, 0, 500))

                  conn
                  |> put_resp_header(@request_id_header, ids)
                  |> put_resp_content_type(hd(pieces).type, nil)
                  |> send_resp(200, Enum.map(pieces, & &1.bytes))

                {:error, reply, pieces} ->
                  submitted? = Enum.any?(pieces, &(&1.job != nil or &1.state == :unknown))
                  speech_error(conn, instance, reply, submitted?, started_at)
              end
            end)
        end
    end
  end

  # hermes sends a fresh key per call and keeps it across its client's retries.
  # Without one, the request itself is the key: the same text in the same voice
  # within 15 min is the same audio.
  defp idempotency_key(conn, params) do
    case get_req_header(conn, "x-idempotency-key") ++ get_req_header(conn, "idempotency-key") do
      [k | _] when byte_size(k) in 1..200 ->
        "key:" <> k

      _ ->
        body = :erlang.term_to_binary(Map.take(params, ~w(input instructions speed voice model)))
        "body:" <> Base.encode16(:crypto.hash(:sha256, body), case: :lower)
    end
  end

  defp plan_pieces(input, params, pair) do
    speed = if is_number(params["speed"]), do: params["speed"]

    input
    |> Speech.pieces(params["instructions"], speed, pair.entry)
    |> Enum.map(fn req ->
      %{req: Map.merge(req, %{"model" => pair.model, "voice" => pair.voice}), job: nil, state: :new, bytes: nil, type: nil}
    end)
  end

  # Every piece in order; progress is stored after each step.
  defp speak(instance, id, pieces) do
    pieces
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, pieces}, fn {_piece, i}, {:ok, acc} ->
      case piece(instance, Enum.at(acc, i), fn p -> save(id, acc, i, p) end) do
        {:ok, done} ->
          acc = List.replace_at(acc, i, done)
          SpeechJobs.put(id, acc)
          {:cont, {:ok, acc}}

        {:error, reply, now} ->
          acc = List.replace_at(acc, i, now)
          SpeechJobs.put(id, acc)
          {:halt, {:error, reply, acc}}
      end
    end)
  end

  defp save(id, acc, i, p), do: SpeechJobs.put(id, List.replace_at(acc, i, p))

  defp piece(_instance, %{bytes: b} = p, _save) when is_binary(b), do: {:ok, p}

  defp piece(_instance, %{state: :unknown} = p, _save),
    do: {:error, {:fail, 502, "an earlier attempt of this request may have started a job", "server_error"}, p}

  defp piece(instance, %{job: job} = p, _save) when is_binary(job), do: await(instance, p)

  defp piece(instance, p, save) do
    case submit_piece(instance, p.req, 2) do
      {:ok, job} ->
        p = %{p | job: job, state: :submitted}
        save.(p)
        await(instance, p)

      {:unknown, reply} ->
        {:error, reply, %{p | state: :unknown}}

      {:error, reply} ->
        {:error, reply, p}
    end
  end

  # Quote, then submit at that price; `tries` covers one re-quote after a
  # price_changed.
  defp submit_piece(instance, req, tries) do
    key = instance.ruoc_api_key

    case Audio.quote_price(key, req) do
      {:ok, kopecks} ->
        case Audio.submit(key, req, kopecks) do
          {:ok, job, _headers} ->
            {:ok, job}

          {:status, 409, _headers, _body} when tries > 1 ->
            submit_piece(instance, req, tries - 1)

          # A retry would only meet the same change.
          {:status, 409, _headers, _body} ->
            {:error, {:final, 502, "the voice price keeps changing; try again later", "server_error"}}

          {:status, 502, _headers, body} = refused ->
            case Audio.error_of(body) do
              {"upstream_error", _} ->
                {:unknown, {:fail, 502, "the voice provider may have started the job", "server_error"}}

              _ ->
                {:error, refusal(refused)}
            end

          {:status, _status, _headers, _body} = refused ->
            {:error, refusal(refused)}

          {:error, reason} ->
            Logger.error("[ruoc] #{instance.name} tts submit: #{inspect(reason)}")

            if Audio.sent?(reason),
              do: {:unknown, {:fail, 502, "the voice provider may have started the job", "server_error"}},
              else: {:error, {:fail, 502, "ruoc-gateway unavailable", "api_error"}}
        end

      {:status, _status, _headers, _body} = refused ->
        {:error, refusal(refused)}

      {:error, reason} ->
        Logger.error("[ruoc] #{instance.name} tts quote unreachable: #{inspect(reason)}")
        {:error, {:fail, 502, "ruoc-gateway unavailable", "api_error"}}
    end
  end

  defp refusal({:status, status, headers, body}) do
    if usage_limit?(status, body),
      do: {:plan, status, headers},
      else: {:relay, status, headers, body}
  end

  defp await(instance, p) do
    deadline = System.monotonic_time(:millisecond) + Application.get_env(:druzhok_web, :speech_wait_ms, 90_000)
    poll(instance, p, deadline)
  end

  defp poll(instance, p, deadline) do
    key = instance.ruoc_api_key

    case Audio.status(key, p.job) do
      {:ok, %{"status" => "completed"}} ->
        case Audio.content(key, p.job, receive_timeout: 60_000) do
          {:ok, bytes, type} ->
            {:ok, %{p | bytes: bytes, type: type, state: :done}}

          other ->
            Logger.warning("[ruoc] #{instance.name} tts #{p.job} download failed: #{inspect(other) |> String.slice(0, 200)}")
            {:error, {:fail, 502, "the voice could not be downloaded", "server_error"}, p}
        end

      {:ok, %{"status" => s} = st} when s in ["failed", "cancelled", "expired"] ->
        message = "the voice job ended: #{st["error"] || s}"
        {:error, {:fail, 502, message, "server_error"}, p}

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:fail, 504, "the voice job did not finish in time", "server_error"}, p}
        else
          Process.sleep(Application.get_env(:druzhok_web, :speech_poll_ms, 1_000))
          poll(instance, p, deadline)
        end
    end
  end

  defp speech_error(conn, instance, reply, submitted?, started_at) do
    conn =
      if submitted? or elem(reply, 0) == :final,
        do: put_resp_header(conn, "x-should-retry", "false"),
        else: conn

    case reply do
      {:plan, status, headers} ->
        request_id = request_id(headers)
        tell_owner_of_limit(instance, status)
        log(instance, "tts", request_id, started_at, "HTTP #{status} -> balance notice")

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(402, Jason.encode!(%{error: %{message: BalanceNotice.text(instance), type: "insufficient_quota"}}))

      {:relay, status, headers, body} ->
        request_id = request_id(headers)
        log(instance, "tts", request_id, started_at, "HTTP #{status}")

        conn
        |> relay_headers(headers, request_id)
        |> send_resp(status, body)

      {kind, status, message, type} when kind in [:fail, :final] ->
        log(instance, "tts", nil, started_at, "#{status} #{message}")
        json_error(conn, status, message, type)
    end
  end

  # --- Shared -----------------------------------------------------------------

  # Treated as a plan's refusal: a 402, or a 429 `usage_limit_reached` (a spent
  # window). Every other 429 and ruoc's 503 `plan_unservable` are left alone.
  defp plan_refusal({:ok, status, headers, body} = result) do
    if plan_refused?(status, body), do: {:plan_refused, status, headers, body}, else: result
  end

  defp plan_refusal(result), do: result

  defp plan_refused?(status, body), do: status == 402 or usage_limit?(status, body)

  defp usage_limit?(429, body) do
    match?({:ok, %{"error" => %{"type" => @usage_limit_type}}}, Jason.decode(body))
  end

  defp usage_limit?(_status, _body), do: false

  # Outside chat only a spent window tells the owner; a 402 there never has.
  defp tell_owner_of_limit(instance, 429), do: Druzhok.Cabinet.out_of_money(instance.id)
  defp tell_owner_of_limit(_instance, _status), do: :ok

  defp request_id(headers) do
    case List.keyfind(headers, @request_id_header, 0) do
      {_, id} -> id
      nil -> nil
    end
  end

  # Content-type and the request id come from the gateway; nothing else does.
  defp relay_headers(conn, headers, request_id) do
    conn =
      case List.keyfind(headers, "content-type", 0) do
        {_, ct} -> put_resp_header(conn, "content-type", ct)
        nil -> put_resp_content_type(conn, "application/json")
      end

    if request_id, do: put_resp_header(conn, @request_id_header, request_id), else: conn
  end

  defp error_message(body, fallback) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"message" => msg}}} when is_binary(msg) -> msg
      _ -> fallback
    end
  end

  defp json_error(conn, status, message, type) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: %{message: message, type: type}}))
  end

  defp log(instance, kind, request_id, started_at, outcome) do
    latency = System.monotonic_time(:millisecond) - started_at
    Logger.info("[ruoc] #{instance.name} #{kind} req=#{request_id || "-"} #{latency}ms #{outcome}")
  end

  defp meter(instance, kind, model, usage, started_at, request_body, response_preview, request_id, prompt_preview \\ nil) do
    log(instance, kind, request_id, started_at, "ok")

    Usage.log(%{
      instance_id: instance.id,
      model: model,
      prompt_tokens: usage.prompt_tokens,
      completion_tokens: usage.completion_tokens,
      total_tokens: usage.prompt_tokens + usage.completion_tokens,
      cost_cents: 0,
      request_type: kind,
      requested_model: model,
      resolved_model: model,
      provider: "ruoc",
      latency_ms: System.monotonic_time(:millisecond) - started_at,
      prompt_preview: prompt_preview || (request_body && LlmFormat.prompt_preview(request_body)),
      response_preview: response_preview && String.slice(response_preview, 0, 500)
    })
  end
end
