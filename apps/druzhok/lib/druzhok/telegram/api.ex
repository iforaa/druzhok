defmodule Druzhok.Telegram.API do
  @moduledoc """
  Raw Telegram Bot API client. No framework — just Finch HTTP calls.
  """

  def get_me(token) do
    call(token, "getMe", %{})
  end

  def get_updates(token, offset, timeout \\ 30) do
    call(token, "getUpdates", %{offset: offset, timeout: timeout})
  end

  def send_message(token, chat_id, text, opts \\ %{}) do
    call(token, "sendMessage", Map.merge(%{chat_id: chat_id, text: text}, opts))
  end

  @doc """
  `send_message/4` keeping the HTTP status of a refusal: `{:ok, result}`,
  `{:error, {:http, status, body}}` for a non-200 answer (body as sent),
  `{:error, map}` for a 200 with `ok: false`, `{:error, transport}` when no
  answer came, `{:error, {:not_sent, why}}` for the known cases where Finch
  had no connection (no pool, pool checkout timeout or exit): nothing went
  out. Other failures raise or exit; `Druzhok.Reminders` decides by phase.
  Options: `:finch` (default `Druzhok.Finch`), `:receive_timeout` (35 s, each
  read), `:pool_timeout` (5 s).
  Plain reminders (`Druzhok.Reminders`) classify by the status first.
  """
  def send_message_status(token, chat_id, text, params \\ %{}, opts \\ [])
  def send_message_status(nil, _, _, _, _), do: {:error, :no_token}

  def send_message_status(token, chat_id, text, params, opts) do
    body = Jason.encode!(Map.merge(%{chat_id: chat_id, text: text}, params))
    headers = [{"content-type", "application/json"}]
    finch = Keyword.get(opts, :finch, Druzhok.Finch)

    request_opts = [
      receive_timeout: Keyword.get(opts, :receive_timeout, 35_000),
      pool_timeout: Keyword.get(opts, :pool_timeout, 5_000)
    ]

    case Finch.build(:post, bot_url(token, "sendMessage"), headers, body)
         |> Finch.request(finch, request_opts) do
      {:ok, %{status: 200, body: resp}} ->
        case Jason.decode(resp) do
          {:ok, %{"ok" => true, "result" => result}} -> {:ok, result}
          {:ok, %{} = other} -> {:error, other}
          _ -> {:error, {:http, 200, resp}}
        end

      {:ok, %{status: status, body: resp}} ->
        {:error, {:http, status, resp}}

      # Finch found no pool to check a connection out of.
      {:error, %Finch.Error{reason: :pool_not_available}} ->
        {:error, {:not_sent, :pool_not_available}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    # Finch 0.24's pool checkout timeout.
    e in RuntimeError ->
      if String.starts_with?(Exception.message(e), "Finch was unable to provide a connection"),
        do: {:error, {:not_sent, :pool_timeout}},
        else: reraise(e, __STACKTRACE__)

    # This Finch instance not running: its own registry is unknown.
    e in ArgumentError ->
      finch = Keyword.get(opts, :finch, Druzhok.Finch)

      if e.message == "unknown registry: " <> inspect(finch),
        do: {:error, {:not_sent, :no_finch}},
        else: reraise(e, __STACKTRACE__)

    # Starting the host's pool found Finch's supervisor registry gone.
    e in CaseClauseError ->
      finch = Keyword.get(opts, :finch, Druzhok.Finch)
      registry = "unknown registry: " <> inspect(:"#{finch}.SupervisorRegistry")

      case e.term do
        {:error, {%ArgumentError{message: ^registry}, _}} -> {:error, {:not_sent, :no_finch}}
        _ -> reraise(e, __STACKTRACE__)
      end
  catch
    # NimblePool's checkout call failed (pool dead or gone): no connection yet.
    # Anything after the checkout stays a plain error (maybe delivered).
    :exit, {_, {NimblePool, :checkout, _}} ->
      {:error, {:not_sent, :checkout}}

    # Starting the host's pool found Finch's pool supervisor gone.
    :exit, {:noproc, {GenServer, :call, [sup | _]}} = reason ->
      if sup == :"#{Keyword.get(opts, :finch, Druzhok.Finch)}.PoolSupervisor",
        do: {:error, {:not_sent, :no_finch}},
        else: exit(reason)
  end

  def delete_message(token, chat_id, message_id) do
    call(token, "deleteMessage", %{chat_id: chat_id, message_id: message_id})
  end

  def set_webhook(token, params), do: call(token, "setWebhook", params)

  def send_photo(token, chat_id, photo, opts \\ %{})

  def send_photo(token, chat_id, {:upload, bytes}, opts) do
    boundary = "druzhok-" <> Base.encode16(:crypto.strong_rand_bytes(16))
    fields = Map.merge(%{chat_id: chat_id}, opts)

    body =
      Enum.map(fields, fn {key, value} ->
        value = if is_map(value), do: Jason.encode!(value), else: to_string(value)

        [
          "--",
          boundary,
          "\r\nContent-Disposition: form-data; name=\"",
          to_string(key),
          "\"\r\n\r\n",
          value,
          "\r\n"
        ]
      end)

    body = [
      body,
      "--",
      boundary,
      "\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"intro.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n",
      bytes,
      "\r\n--",
      boundary,
      "--\r\n"
    ]

    request(
      token,
      "sendPhoto",
      [{"content-type", "multipart/form-data; boundary=" <> boundary}],
      body
    )
  end

  def send_photo(token, chat_id, photo, opts),
    do: call(token, "sendPhoto", Map.merge(%{chat_id: chat_id, photo: photo}, opts))

  @doc """
  Sends a file as audio (`sendAudio`, mp3/m4a: Telegram's player) or as a
  document (`sendDocument`, anything else), uploaded from `bytes` with
  `filename`. A big upload gets a longer timeout than a call.
  """
  def send_audio(token, chat_id, {:upload, bytes, filename, type}, opts \\ %{}),
    do: upload(token, "sendAudio", "audio", chat_id, bytes, filename, type, opts)

  def send_document(token, chat_id, {:upload, bytes, filename, type}, opts \\ %{}),
    do: upload(token, "sendDocument", "document", chat_id, bytes, filename, type, opts)

  defp upload(token, method, field, chat_id, bytes, filename, type, opts) do
    boundary = "druzhok-" <> Base.encode16(:crypto.strong_rand_bytes(16))

    fields =
      for {key, value} <- Map.merge(%{chat_id: chat_id}, opts) do
        value = if is_map(value), do: Jason.encode!(value), else: to_string(value)
        ["--", boundary, "\r\nContent-Disposition: form-data; name=\"", to_string(key), "\"\r\n\r\n", value, "\r\n"]
      end

    safe = String.replace(filename, ~r/["\r\n\\]/, "_")

    body = [
      fields,
      "--",
      boundary,
      "\r\nContent-Disposition: form-data; name=\"#{field}\"; filename=\"#{safe}\"\r\nContent-Type: #{type}\r\n\r\n",
      bytes,
      "\r\n--",
      boundary,
      "--\r\n"
    ]

    request(token, method, [{"content-type", "multipart/form-data; boundary=" <> boundary}], body, 300_000)
  end

  @doc """
  Set the bot's own profile photo (Bot API 9.4 `setMyProfilePhoto`) from JPEG
  bytes: an `InputProfilePhotoStatic` whose file goes up as a new upload.
  """
  def set_my_profile_photo(token, jpeg) when is_binary(jpeg) do
    boundary = "druzhok-" <> Base.encode16(:crypto.strong_rand_bytes(16))
    photo = Jason.encode!(%{type: "static", photo: "attach://avatar"})

    body = [
      "--",
      boundary,
      "\r\nContent-Disposition: form-data; name=\"photo\"\r\n\r\n",
      photo,
      "\r\n",
      "--",
      boundary,
      "\r\nContent-Disposition: form-data; name=\"avatar\"; filename=\"avatar.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n",
      jpeg,
      "\r\n--",
      boundary,
      "--\r\n"
    ]

    request(
      token,
      "setMyProfilePhoto",
      [{"content-type", "multipart/form-data; boundary=" <> boundary}],
      body
    )
  end

  def edit_message_text(token, chat_id, message_id, text, opts \\ %{}) do
    call(
      token,
      "editMessageText",
      Map.merge(
        %{
          chat_id: chat_id,
          message_id: message_id,
          text: text
        },
        opts
      )
    )
  end

  def send_chat_action(token, chat_id, action \\ "typing") do
    call(token, "sendChatAction", %{chat_id: chat_id, action: action})
  end

  def answer_callback_query(token, callback_query_id, opts \\ %{}) do
    call(token, "answerCallbackQuery", Map.merge(%{callback_query_id: callback_query_id}, opts))
  end

  @doc "Sets one chat's menu button (`chat_id`), e.g. `%{type: \"web_app\", text: …, web_app: %{url: …}}`."
  def set_chat_menu_button(token, chat_id, menu_button) do
    call(token, "setChatMenuButton", %{chat_id: chat_id, menu_button: menu_button})
  end

  @doc "Changes the calling bot's own BotFather settings (Bot API 10.5), e.g. `%{can_read_all_group_messages: true}`."
  def set_my_settings(token, settings) when is_map(settings) do
    call(token, "setMySettings", settings)
  end

  def get_managed_bot_token(token, bot_user_id) do
    call(token, "getManagedBotToken", %{user_id: bot_user_id})
  end

  def get_file(token, file_id), do: call(token, "getFile", %{file_id: file_id})

  @doc """
  Downloads a file `getFile` named (`file_path`): `{:ok, bytes}`, or
  `{:error, :too_large}` past `max_bytes` (the download stops there),
  `{:error, {:http, status}}` or `{:error, reason}`. The whole download gets
  `timeout_ms`.
  """
  def download_file(nil, _, _, _), do: {:error, :no_token}
  def download_file(token, file_path, max_bytes, timeout_ms) do
    url = "#{base_url()}/file/bot#{token}/#{file_path}"

    acc = {nil, [], 0}

    fun = fn
      {:status, status}, {_, body, n} -> {:cont, {status, body, n}}
      {:headers, _}, acc -> {:cont, acc}
      {:data, data}, {status, body, n} ->
        n = n + byte_size(data)
        if n > max_bytes, do: {:halt, {:too_large, [], n}}, else: {:cont, {status, [body | data], n}}

      _trailers, acc -> {:cont, acc}
    end

    case Finch.build(:get, url)
         |> Finch.stream_while(Druzhok.Finch, acc, fun, receive_timeout: timeout_ms, request_timeout: timeout_ms) do
      {:ok, {:too_large, _, _}} -> {:error, :too_large}
      {:ok, {200, body, _}} -> {:ok, IO.iodata_to_binary(body)}
      {:ok, {status, _, _}} -> {:error, {:http, status}}
      {:error, reason, _acc} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # Overridable so tests can point the client at a local stub.
  @default_url Application.compile_env(:druzhok, :telegram_api_default, "https://api.telegram.org")
  defp base_url,
    do: Application.get_env(:druzhok, :telegram_api_base) || @default_url

  defp bot_url(token, method), do: "#{base_url()}/bot#{token}/#{method}"

  defp call(token, method, params) do
    body = Jason.encode!(params)
    headers = [{"content-type", "application/json"}]

    request(token, method, headers, body)
  end

  defp request(token, method, headers, body, timeout \\ 35_000)
  defp request(nil, _, _, _, _), do: {:error, :no_token}
  defp request(token, method, headers, body, timeout) do
    case Finch.build(:post, bot_url(token, method), headers, body)
         |> Finch.request(Druzhok.Finch, receive_timeout: timeout) do
      {:ok, %{status: 200, body: resp}} ->
        case Jason.decode!(resp) do
          %{"ok" => true, "result" => result} -> {:ok, result}
          other -> {:error, other}
        end

      {:ok, %{body: resp}} ->
        {:error, resp}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
