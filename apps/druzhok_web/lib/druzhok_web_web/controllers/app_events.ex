defmodule DruzhokWebWeb.AppEvents do
  @moduledoc "Stream only the authenticated bot's runs, including Hermes replay on reconnect."
  import Plug.Conn
  alias Druzhok.App.{Chats, Hermes, Watcher}
  alias DruzhokWebWeb.Plugs.AppAuth

  def stream(conn, b, id) do
    if Druzhok.Repo.exists?(Chats.run(b, id)) do
      result =
        Hermes.with_awake(b, fn current ->
          with {:ok, req} <- Hermes.build(current, :get, "/v1/runs/#{id}/events", nil) do
            last = List.first(get_req_header(conn, "last-event-id")) || conn.params["last_seq"]

            req =
              if is_binary(last) and Regex.match?(~r/\A\d+\z/, last),
                do: %{req | headers: [{"last-event-id", last} | req.headers]},
                else: req

            proxy(conn, b, id, req)
          end
        end)

      case result do
        {:error, type} -> AppAuth.error(conn, type)
        conn -> conn
      end
    else
      AppAuth.error(conn, :not_found)
    end
  end

  defp proxy(conn, b, id, req) do
    key = {b.id, id}

    try do
      result =
        Finch.stream_while(
          req,
          Druzhok.LocalFinch,
          conn,
          fn
            {:status, 200}, c ->
              Registry.register(Druzhok.App.Streams, key, nil)
              {:cont, c |> put_resp_content_type("text/event-stream") |> send_chunked(200)}

            {:status, 404}, c ->
              {:halt, AppAuth.error(c, :not_found)}

            {:status, _}, c ->
              {:halt, AppAuth.error(c, :waking)}

            {:data, data}, c ->
              case chunk(c, data) do
                {:ok, next} ->
                  # Completion may precede the watcher's next five-second pass.
                  if String.contains?(data, ": stream closed\n\n"),
                    do: Watcher.finish(b, id, "streamed")

                  {:cont, next}

                _ ->
                  {:halt, c}
              end

            _, c ->
              {:cont, c}
          end,
          receive_timeout: 90_000
        )

      case result do
        {:ok, c} -> c
        {:error, _, %{state: :chunked} = c} -> c
        _ -> {:error, :waking}
      end
    after
      Registry.unregister(Druzhok.App.Streams, key)
    end
  end
end
