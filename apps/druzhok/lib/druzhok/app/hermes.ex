defmodule Druzhok.App.Hermes do
  @moduledoc "The only app transport to a tenant. Recheck ownership and listener before sending credentials."
  import Ecto.Query
  alias Druzhok.{AppPort, BotNet, Inflight, Instance, Lifecycle, Repo}

  def with_awake(bot, fun) do
    ref = Inflight.enter(bot.id)

    try do
      with {:ok, current} <- ensure_awake(bot), do: fun.(current)
    after
      Druzhok.App.Identity.touch(bot.id)
      Inflight.leave(ref)
    end
  end

  def ensure_awake(bot) do
    wait(
      bot,
      System.monotonic_time(:millisecond) + Application.get_env(:druzhok, :app_wake_ms, 60_000)
    )
  end

  defp wait(bot, deadline) do
    with %Instance{active: true, delete_requested: false} = b <- Repo.get(Instance, bot.id),
         true <-
           b.api_server_key == bot.api_server_key and b.app_account_id == bot.app_account_id,
         true <- Lifecycle.Bot.backoff_over?(b) do
      cond do
        b.sleeping and b.start_seq == b.applied_seq ->
          # A concurrent request, stop, or failed start wins over this wake.
          Repo.update_all(
            from(i in Instance,
              where:
                i.id == ^b.id and i.active and i.sleeping and
                  not i.delete_requested and i.start_seq == ^b.start_seq and
                  i.start_failures == ^b.start_failures
            ),
            inc: [start_seq: 1]
          )

          Lifecycle.poke(b.id)
          Lifecycle.Scheduler.poke()
          again(bot, deadline)

        b.sleeping or b.start_seq != b.applied_seq ->
          again(bot, deadline)

        healthy?(b) ->
          {:ok, b}

        true ->
          again(bot, deadline)
      end
    else
      _ -> {:error, :waking}
    end
  end

  defp again(bot, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, :waking}
    else
      Process.sleep(250)
      wait(bot, deadline)
    end
  end

  defp healthy?(b) do
    with {:ok, req} <- build(b, :get, "/health", nil),
         {:ok, %{status: 200}} <- Finch.request(req, Druzhok.LocalFinch, receive_timeout: 1000) do
      true
    else
      _ -> false
    end
  end

  def request(b, method, path, body \\ nil) do
    with {:ok, req} <- build(b, method, path, body),
         {:ok, %{status: status, body: data}} <-
           Finch.request(req, Druzhok.LocalFinch, receive_timeout: 30_000) do
      case status do
        404 ->
          {:error, :not_found}

        n when n in 200..299 ->
          if data == "", do: {:ok, %{}}, else: Jason.decode(data)

        n when n in [400, 500] and method == :post ->
          # H1's cron handler wraps the expired one-shot ValueError in a 500.
          # There is no typed code. Keep every other 500 retryable.
          cond do
            expired_resume?(path, data) -> {:error, :expired_job}
            n == 400 -> {:error, :invalid_request}
            true -> {:error, :unavailable}
          end

        409 when method in [:post, :delete] ->
          case Jason.decode(data) do
            {:ok, %{"error" => %{"code" => "session_active_turn"}}} ->
              if String.starts_with?(path, "/api/sessions/") and
                   (method == :delete or String.ends_with?(path, "/messages")),
                 do: {:error, :active_turn},
                 else: {:error, :invalid_request}

            _ ->
              {:error, :invalid_request}
          end

        n when n in 400..499 and n not in [401, 403] ->
          {:error, :invalid_request}

        _ ->
          {:error, :unavailable}
      end
    else
      _ -> {:error, :waking}
    end
  end

  defp expired_resume?("/api/jobs/" <> rest, data) do
    with true <- String.ends_with?(rest, "/resume"),
         {:ok, %{"error" => "Cannot resume: one-shot time " <> reason}} <- Jason.decode(data) do
      String.contains?(reason, " is in the past ") and
        String.ends_with?(reason, "and will never fire.")
    else
      _ -> false
    end
  end

  defp expired_resume?(_, _), do: false

  def build(b, method, path, body) do
    port = AppPort.running_port(b)

    if port && b.api_server_key &&
         (b.started_net_isolated || Druzhok.Telegram.ListenerOwner.check(b.name, port) == :ok) do
      host = if b.started_net_isolated, do: BotNet.addr(b), else: "127.0.0.1"
      base = Application.get_env(:druzhok, :app_test_endpoint, "http://#{host}:#{port}")

      headers = [
        {"authorization", "Bearer " <> b.api_server_key},
        {"content-type", "application/json"}
      ]

      {:ok, Finch.build(method, base <> path, headers, body && Jason.encode!(body))}
    else
      {:error, :waking}
    end
  end
end
