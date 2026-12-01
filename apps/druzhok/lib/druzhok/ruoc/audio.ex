defmodule Druzhok.Ruoc.Audio do
  @moduledoc """
  ruoc-gateway's audio jobs under a bot's own key (spec `docs/superpowers/specs/2026-11-30-voice-music-design.md`, gateway
  contract): `POST /v1/audio/quote` for the price, `POST /v1/audio` with
  `max_kopecks` to start one, `GET /v1/videos/{id}` for its status and
  `GET /v1/videos/{id}/content/0` for the file, `POST /v1/audio/references`
  for a song's reference recording (free, kept 1 h). An audio job is a video job at
  the gateway: the same reservation, the same 90 min lifetime.

  Every call answers what the gateway said, unchanged in meaning; deciding
  what it means for money is the caller's (`Druzhok.Music`, the speech proxy).
  """

  alias Druzhok.Ruoc.Client

  # The gateway gives a provider 60 s to accept a submit.
  @submit_timeout 75_000
  # A submit with a reference: the gateway's Mureka upload (40 s) comes first.
  @reference_submit_timeout 150_000
  @reference_upload_timeout 45_000
  @read_timeout 30_000
  # A song can be tens of megabytes.
  @download_timeout 180_000

  @doc """
  The price of `request` (`model`, `text` and the operation's own fields):
  `{:ok, kopecks}`, `{:status, status, headers, body}` for a refusal, or
  `{:error, reason}` when the gateway was not reached.
  """
  def quote_price(key, request, opts \\ []) do
    timeout = Keyword.get(opts, :receive_timeout, @read_timeout)

    case Client.post("/v1/audio/quote", key, Jason.encode!(request), receive_timeout: timeout) do
      {:ok, 200, headers, body} ->
        case Jason.decode(body) do
          {:ok, %{"kopecks" => k}} when is_integer(k) and k >= 0 -> {:ok, k}
          _ -> {:status, 502, headers, body}
        end

      {:ok, status, headers, body} ->
        {:status, status, headers, body}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Starts the job at `max_kopecks`: `{:ok, job_id, headers}`,
  `{:status, status, headers, body}`, or `{:error, reason}` (the gateway may or
  may not have started it: see `sent?/1`).
  """
  def submit(key, request, max_kopecks, opts \\ []) do
    body = request |> Map.put("max_kopecks", max_kopecks) |> Jason.encode!()
    default = if Map.has_key?(request, "reference_id"), do: @reference_submit_timeout, else: @submit_timeout
    timeout = Keyword.get(opts, :receive_timeout, default)

    case Client.post("/v1/audio", key, body, receive_timeout: timeout) do
      {:ok, 200, headers, resp} ->
        case Jason.decode(resp) do
          {:ok, %{"id" => id}} when is_binary(id) and id != "" -> {:ok, id, headers}
          # Accepted, but the answer cannot be read: the job may be running.
          _ -> {:error, {:unreadable_submit_reply, String.slice(resp, 0, 200)}}
        end

      {:ok, status, headers, resp} ->
        {:status, status, headers, resp}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Uploads a reference recording (mp3, at most 10 MB): `{:ok, "aref_…"}`,
  `{:status, status, headers, body}` (413 `reference_too_large`, 400
  `reference_format`, 429) or `{:error, reason}`. Free: nothing is charged
  whatever the outcome.
  """
  def upload_reference(key, mp3, opts \\ []) do
    timeout = Keyword.get(opts, :receive_timeout, @reference_upload_timeout)

    case Client.post_raw("/v1/audio/references", key, "audio/mpeg", mp3, receive_timeout: timeout) do
      {:ok, status, headers, body} when status in [200, 201] ->
        case Jason.decode(body) do
          {:ok, %{"id" => "aref_" <> _ = id}} -> {:ok, id}
          _ -> {:status, 502, headers, body}
        end

      {:ok, status, headers, body} ->
        {:status, status, headers, body}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether a submit's transport error left the request possibly delivered.
  Only a refused or unresolvable connection proves it never left: a timeout
  or a closed socket may have come after the gateway took the job.
  """
  def sent?(%Mint.TransportError{reason: reason})
      when reason in [:econnrefused, :nxdomain, :ehostunreach, :enetunreach],
      do: false

  # Finch's "no free connection in the pool" (Client rescues it) and a gone
  # pool are raised before a byte is written.
  def sent?(%RuntimeError{}), do: false
  def sent?({:noproc, _}), do: false
  def sent?(_reason), do: true

  @doc """
  The job's status: `{:ok, %{"status" => ..., "error" => ...}}`,
  `{:status, status, headers, body}`, or `{:error, reason}`.
  """
  def status(key, job_id) do
    case Client.get("/v1/videos/#{URI.encode(job_id, &URI.char_unreserved?/1)}", key, receive_timeout: @read_timeout) do
      {:ok, 200, headers, body} ->
        case Jason.decode(body) do
          {:ok, %{"status" => s} = st} when is_binary(s) -> {:ok, st}
          _ -> {:status, 502, headers, body}
        end

      {:ok, status, headers, body} ->
        {:status, status, headers, body}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The job's file: `{:ok, bytes, content_type}`, `{:status, ...}` or `{:error, reason}`."
  def content(key, job_id, opts \\ []) do
    path = "/v1/videos/#{URI.encode(job_id, &URI.char_unreserved?/1)}/content/0"

    case Client.get(path, key, receive_timeout: Keyword.get(opts, :receive_timeout, @download_timeout)) do
      {:ok, 200, headers, body} ->
        type =
          case List.keyfind(headers, "content-type", 0) do
            {_, ct} -> ct
            nil -> "application/octet-stream"
          end

        {:ok, body, type}

      {:ok, status, headers, body} ->
        {:status, status, headers, body}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The gateway's error `{type, message}` from a body, or `{nil, nil}`."
  def error_of(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{} = e}} -> {e["type"], e["message"]}
      _ -> {nil, nil}
    end
  end

  @doc "Kopecks as Russian rubles: «12 ₽», «12,50 ₽»."
  def rub(kopecks) when is_integer(kopecks) do
    case rem(kopecks, 100) do
      0 -> "#{div(kopecks, 100)} ₽"
      k -> "#{div(kopecks, 100)},#{k |> Integer.to_string() |> String.pad_leading(2, "0")} ₽"
    end
  end
end
