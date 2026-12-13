defmodule Druzhok.App.Chats do
  @moduledoc "Only root ids created through the app cross this boundary."
  import Ecto.Query
  import Druzhok.App.Accounts, only: [rows: 2]
  alias Druzhok.{Repo, Runtime.Hermes.Voice}
  alias Druzhok.App.Hermes

  def list(b) do
    sessions =
      Repo.all(
        from(s in rows("app_sessions", b),
          order_by: [desc: s.id],
          select: %{session_id: s.session_id, title: s.title, created_at: s.created_at}
        )
      )

    %{
      sessions:
        Enum.map(sessions, &Map.update!(&1, :created_at, fn t -> DateTime.from_unix!(t) end))
    }
  end

  def owns?(b, id) when is_binary(id), do: Repo.exists?(session(b, id))
  def owns?(_, _), do: false
  defp session(b, id), do: from(s in rows("app_sessions", b), where: s.session_id == ^id)
  def run(b, id), do: from(r in rows("app_runs", b), where: r.run_id == ^id)

  def safe?(id),
    do: is_binary(id) and Regex.match?(~r/\A[a-zA-Z0-9_-][a-zA-Z0-9_.:-]{0,255}\z/, id)

  # Caller holds the account lock and has checked readiness.
  def main(%{app_main_session: nil} = b), do: create(b, nil, true)
  def main(b), do: {:ok, %{session_id: b.app_main_session}}

  def create(b, title, main \\ false)

  def create(b, title, main) when is_nil(title) or is_binary(title) do
    with {:ok, %{"session" => %{"id" => id} = s}} <-
           Hermes.request(b, :post, "/api/sessions", %{source: "api_server", title: title}),
         true <- safe?(id) do
      Repo.transaction(fn ->
        Repo.insert_all("app_sessions", [
          %{
            instance_id: b.id,
            session_id: id,
            title: s["title"] || title,
            created_at: System.system_time(:second)
          }
        ])

        if main, do: Repo.update!(Ecto.Changeset.change(b, app_main_session: id))
        %{session_id: id}
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  def create(_, _, _), do: {:error, :invalid_request}

  def action(b, id, op, p) do
    cond do
      not owns?(b, id) -> {:error, :not_found}
      op == :delete and b.app_main_session == id -> {:error, :main_chat}
      true -> Hermes.with_awake(b, &execute(&1, id, op, p))
    end
  end

  defp execute(b, id, :messages, params) do
    query =
      params
      |> Map.take(~w(limit offset order before_cursor include_compacted tool_preview_chars))
      |> Map.put_new("include_compacted", "true")

    if Enum.all?(query, fn {_, value} -> is_binary(value) end) do
      Hermes.request(b, :get, "/api/sessions/#{id}/messages?" <> URI.encode_query(query))
    else
      {:error, :invalid_request}
    end
  end

  defp execute(b, id, :rename, %{"title" => title}) when is_binary(title) do
    with {:ok, resp} <- Hermes.request(b, :patch, "/api/sessions/#{id}", %{title: title}) do
      Repo.update_all(session(b, id), set: [title: get_in(resp, ["session", "title"]) || title])
      {:ok, %{session_id: id}}
    end
  end

  defp execute(b, id, :delete, _) do
    with {result, detail} when result == :ok or detail == :not_found <-
           Hermes.request(b, :delete, "/api/sessions/#{id}") do
      Repo.transaction(fn ->
        Repo.delete_all(from(r in rows("app_runs", b), where: r.session_id == ^id))
        Repo.delete_all(session(b, id))
        %{ok: true}
      end)
    end
  end

  defp execute(b, id, :chat, %{"text" => text} = p) when is_binary(text) do
    with {:ok, input} <- input(text, p["image"]),
         {:ok, %{"run_id" => run}} <-
           Hermes.request(b, :post, "/v1/runs", %{
             session_id: id,
             input: input,
             instructions: Voice.app_rules(b)
           }),
         true <- safe?(run) do
      Repo.insert_all("app_runs", [
        %{
          instance_id: b.id,
          session_id: id,
          run_id: run,
          state: "pending",
          started_at: System.system_time(:second)
        }
      ])

      {:ok, %{run_id: run}}
    else
      {:error, _} = e -> e
      _ -> {:error, :unavailable}
    end
  end

  defp execute(_, _, _, _), do: {:error, :invalid_request}

  defp input(text, nil) when text != "", do: {:ok, text}

  defp input(text, %{"mime" => mime, "data" => data})
       when mime in ["image/jpeg", "image/png"] and is_binary(data) and
              byte_size(data) <= 5_592_408 do
    with {:ok, bytes} <- Base.decode64(data), true <- byte_size(bytes) in 1..4_194_304 do
      parts = [
        %{type: "text", text: text},
        %{type: "image_url", image_url: %{url: "data:#{mime};base64,#{data}"}}
      ]

      {:ok, [%{role: "user", content: parts}]}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp input(_, _), do: {:error, :invalid_request}

  def deliver(b, session, text) do
    with {:ok, %{session_id: id}} <-
           if(owns?(b, session), do: {:ok, %{session_id: session}}, else: main(b)),
         {:ok, _} <- append(b, id, text, 5) do
      Druzhok.Apns.notify(b, id, "Напоминание", text)
      {:ok, %{ok: true}}
    end
  end

  # Hermes refuses without writing when the chat has an active turn.
  # Only that explicit conflict can be retried without duplicating text.
  defp append(b, id, text, remaining) do
    case Hermes.request(b, :post, "/api/sessions/#{id}/messages", %{
           role: "assistant",
           content: text
         }) do
      {:error, :active_turn} when remaining > 0 ->
        Process.sleep(250 * (6 - remaining))
        append(b, id, text, remaining - 1)

      {:error, :active_turn} ->
        {:error, :unavailable}

      result ->
        result
    end
  end
end
