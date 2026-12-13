defmodule DruzhokWebWeb.MobileController do
  use DruzhokWebWeb, :controller
  alias Druzhok.{Apns, Repo, Panel}
  alias Druzhok.App.{Accounts, Chats, Hermes, Identity, Jobs}
  alias DruzhokWebWeb.{AppEvents, PanelController}
  alias DruzhokWebWeb.Plugs.{AppAuth, PanelAuth}

  @panel ~w(file save_file skills skill save_skill storage storage_delete site published invites groups group group_privacy)a
  @telegram ~w(groups group group_privacy)a

  # Resolve again inside the same lock as unlink. Streaming holds no lock:
  # a disconnected phone must not block account deletion.
  def action(conn, _) do
    op = action_name(conn)
    b = conn.assigns.instance

    cond do
      op == :delivery ->
        delivery(conn, b, conn.params)

      is_nil(b) and op == :consent and conn.params["granted"] == true ->
        json(conn, %{ok: true})

      is_nil(b) ->
        AppAuth.error(conn, :no_bot)

      op == :events ->
        AppEvents.stream(conn, b, conn.params["run_id"])

      true ->
        Chats.retry_busy(b, op, fn ->
          Identity.lock(b.app_account_id, fn ->
            case Accounts.bot(b.app_account_id) do
              %{id: id} = latest when id == b.id ->
                ref = Druzhok.Inflight.enter(id)

                try do
                  dispatch(assign(conn, :instance, latest), latest, op, conn.params)
                after
                  Druzhok.Inflight.leave(ref)
                end

              _ ->
                {:error, :no_bot}
            end
          end)
        end)
        |> respond(conn)
    end
  end

  defp respond(%Plug.Conn{} = c, _), do: c
  defp respond({:ok, result}, conn), do: json(conn, result)

  defp respond({:error, status, type, message}, conn),
    do: PanelAuth.error(conn, status, type, message)

  defp respond({:error, type}, conn) when is_atom(type), do: AppAuth.error(conn, type)
  defp respond(_, conn), do: AppAuth.error(conn, :unavailable)

  defp delivery(conn, %{app_account_id: nil}, _), do: json(conn, %{ok: true})

  defp delivery(conn, b, %{"text" => text} = p) when is_binary(text) do
    id = p["session_id"]

    attempt = fn ->
      Identity.lock(b.app_account_id, fn ->
        case Accounts.bot(b.app_account_id) do
          %{id: bot_id, app_consent: true} = current when bot_id == b.id ->
            Hermes.with_awake(current, &Chats.deliver(&1, id, text))

          _ ->
            {:ok, %{ok: true}}
        end
      end)
    end

    Chats.retry_busy(b, :delivery, attempt) |> respond(conn)
  end

  defp delivery(conn, _, _), do: AppAuth.error(conn, :invalid_request)

  defp dispatch(_, b, :sessions, _), do: {:ok, Chats.list(b)}
  defp dispatch(_, b, :main, _), do: Hermes.with_awake(b, &Chats.main/1)
  defp dispatch(_, b, :new_session, p), do: Hermes.with_awake(b, &Chats.create(&1, p["title"]))

  defp dispatch(_, b, op, p) when op in [:rename, :messages, :delete, :chat],
    do: Chats.action(b, p["id"], op, p)

  defp dispatch(_, b, :jobs, _) do
    with {:ok, jobs} <- Jobs.list(b), do: {:ok, %{jobs: jobs}}
  end

  defp dispatch(_, b, :delete_job, p), do: Jobs.change(b, p["id"], :delete)
  defp dispatch(_, b, op, p) when op in [:pause, :resume], do: Jobs.change(b, p["id"], op)
  defp dispatch(_, b, :consent, %{"granted" => v}) when is_boolean(v), do: Jobs.consent(b, v)
  defp dispatch(_, _, :consent, _), do: {:error, :invalid_request}
  defp dispatch(_, b, :register, p), do: Apns.register(b, p)
  defp dispatch(_, b, :remove, p), do: Apns.remove(b, p)
  defp dispatch(_, b, :settings, _), do: {:ok, settings(b)}
  defp dispatch(_, b, :save_settings, p), do: save_settings(b, Map.get(p, "changes", p))

  defp dispatch(_, _, :image_models, _) do
    with {:ok, models} <- Panel.image_models() do
      {:ok, %{models: Enum.map(models, &Map.take(&1, [:id, :name, :default]))}}
    end
  end

  defp dispatch(_, _, :voice_models, _) do
    with {:ok, catalog} <- Panel.voice_models() do
      models =
        for model <- catalog.models do
          voices = for v <- model["voices"] || [], do: Map.take(v, ~w(id name language gender))
          Map.take(model, ~w(id name)) |> Map.put("voices", voices)
        end

      {:ok, %{catalog | models: models}}
    end
  end

  defp dispatch(conn, b, :download, p) do
    with {:ok, [_ | _] = segs} <- Panel.Storage.segments(p["path"]),
         false <- hd(segs) == "sites",
         {:ok, %{bytes: bytes, truncated: false}} <-
           Druzhok.TenantFiles.read(
             Druzhok.BotManager.tenant_dir(b.name),
             ["workspace" | segs],
             16 * 1024 * 1024
           ) do
      send_download(conn, {:binary, bytes},
        filename: List.last(segs),
        content_type: "application/octet-stream"
      )
    else
      {:ok, %{truncated: true}} -> PanelAuth.error(conn, 413, "too_large", "Файл больше 16 МБ")
      _ -> {:error, :not_found}
    end
  rescue
    Druzhok.TenantFiles.Error -> {:error, :unavailable}
  end

  defp dispatch(_, %{telegram_token: nil}, op, _) when op in @telegram, do: {:error, :not_found}
  defp dispatch(_, _, :save_file, %{"kind" => k}) when k != "soul", do: {:error, :not_found}
  defp dispatch(conn, _, op, p) when op in @panel, do: apply(PanelController, op, [conn, p])

  defp settings(b) do
    %{
      language: b.language,
      timezone: b.timezone,
      images_enabled: b.image_gen_enabled,
      image_model: b.image_gen_model,
      voice: if(b.tts_voice, do: %{model: b.tts_model, voice: b.tts_voice}),
      voice_replies: b.app_voice_replies
    }
  end

  defp save_settings(b, changes) when is_map(changes) do
    {replies, changes} = Map.pop(changes, "voice_replies", b.app_voice_replies)

    changes =
      Enum.reduce(changes, %{}, fn
        {"images_enabled", v}, acc ->
          Map.put(acc, "image_gen_enabled", v)

        {"image_model", v}, acc ->
          Map.put(acc, "image_gen_model", v)

        {"voice", %{"model" => m, "voice" => v}}, acc ->
          Map.merge(acc, %{"tts_model" => m, "tts_voice" => v})

        {"voice", nil}, acc ->
          Map.merge(acc, %{"tts_model" => nil, "tts_voice" => nil})

        {k, v}, acc ->
          Map.put(acc, k, v)
      end)

    if is_boolean(replies) do
      with {:ok, updated} <- Panel.Settings.save(b, changes) do
        saved = Repo.update!(Ecto.Changeset.change(updated, app_voice_replies: replies))
        {:ok, settings(saved)}
      end
    else
      {:error, :invalid_request}
    end
  end

  defp save_settings(_, _), do: {:error, :invalid_request}
end
