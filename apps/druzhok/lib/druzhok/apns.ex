defmodule Druzhok.Apns do
  @moduledoc "APNs provider tokens (ES256). Only the HTTP/2 pool can send a notification."
  import Ecto.Query
  alias Druzhok.{Instance, Repo}
  alias Druzhok.App.{Accounts, Identity}
  require Logger

  def register(%{app_consent: true} = b, %{"token" => token, "env" => env})
      when env in ["production", "sandbox"] and is_binary(token) do
    if Regex.match?(~r/\A(?:[a-fA-F0-9]{2}){1,256}\z/, token) do
      Repo.insert_all(
        "app_push_tokens",
        [
          %{
            token: String.downcase(token),
            instance_id: b.id,
            env: env,
            updated_at: System.system_time(:microsecond)
          }
        ],
        conflict_target: [:token],
        on_conflict: {:replace, [:instance_id, :env, :updated_at]}
      )

      {:ok, %{ok: true}}
    else
      {:error, :invalid_request}
    end
  end

  def register(_, _), do: {:error, :invalid_request}

  def remove(b, params) do
    q = Accounts.rows("app_push_tokens", b)

    case params["token"] do
      nil -> Repo.delete_all(q)
      t when is_binary(t) -> Repo.delete_all(from(p in q, where: p.token == ^String.downcase(t)))
      _ -> :ok
    end

    {:ok, %{ok: true}}
  end

  def notify(b, session, title, text) do
    if b.app_consent && Repo.exists?(Accounts.rows("app_push_tokens", b)) do
      Task.Supervisor.start_child(Druzhok.App.Tasks, fn -> deliver(b, session, title, text) end)
    end

    :ok
  end

  def deliver(b, session, title, text) do
    body =
      Jason.encode!(%{
        aps: %{alert: %{title: title, body: String.slice(text, 0, 120)}, sound: "default"},
        data: %{session_id: session}
      })

    for {id, token, env, version} <-
          Repo.all(
            from(p in Accounts.rows("app_push_tokens", b),
              join: i in Instance,
              on: i.id == p.instance_id,
              where: i.active and i.app_consent and i.app_account_id == ^b.app_account_id,
              select: {p.id, p.token, p.env, p.updated_at}
            )
          ) do
      case send_one(token, env, body) do
        {:ok, %{status: 200}} ->
          :ok

        {:ok, %{status: status, body: response}} ->
          reason =
            case Jason.decode(response) do
              {:ok, %{"reason" => r}} when is_binary(r) -> String.slice(r, 0, 64)
              _ -> "unknown"
            end

          Logger.warning("APNs bot #{b.id} HTTP #{status} (#{reason})")

          if status == 410 or (status == 400 and reason == "BadDeviceToken") do
            Repo.delete_all(
              from(p in "app_push_tokens", where: p.id == ^id and p.updated_at == ^version)
            )
          end

        {:error, reason} ->
          Logger.warning("APNs delivery failed for bot #{b.id} (#{inspect(error_class(reason))})")
      end
    end
  end

  defp send_one(token, env, body) do
    host = if env == "sandbox", do: "api.sandbox.push.apple.com", else: "api.push.apple.com"
    base = Application.get_env(:druzhok, :apns_endpoint, "https://" <> host)

    headers = [
      {"authorization", "bearer " <> jwt()},
      {"apns-topic", "ru.ruoc.mobile"},
      {"apns-push-type", "alert"},
      {"content-type", "application/json"}
    ]

    Finch.build(:post, base <> "/3/device/" <> token, headers, body)
    |> Finch.request(Druzhok.ApnsFinch, receive_timeout: 10_000)
  rescue
    e -> {:error, e}
  end

  # Error messages can contain credentials. Log only the class.
  defp error_class(%module{}), do: module
  defp error_class(_), do: :transport

  defp jwt do
    key_id = System.fetch_env!("APNS_KEY_ID")
    team = System.fetch_env!("APNS_TEAM_ID")
    cache = {:apns, key_id, team}

    Identity.get(cache) ||
      :global.trans({cache, self()}, fn ->
        Identity.get(cache) || sign(cache, key_id, team)
      end)
  end

  defp sign(cache, kid, team) do
    path = Application.get_env(:druzhok, :apns_key_file, "/etc/druzhok/apns.p8")
    [entry] = :public_key.pem_decode(File.read!(path))
    key = :public_key.pem_entry_decode(entry)

    data =
      encode(Jason.encode!(%{alg: "ES256", kid: kid})) <>
        "." <> encode(Jason.encode!(%{iss: team, iat: System.system_time(:second)}))

    der = :public_key.sign(data, :sha256, key)
    {_, r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    token = data <> "." <> encode(<<r::256, s::256>>)
    Identity.put(cache, token, 3000)
    token
  end

  defp encode(data), do: Base.url_encode64(data, padding: false)
end
