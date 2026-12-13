defmodule Druzhok.AppPort do
  @moduledoc "Private Hermes API listener. Reserve 21000–21999 alongside the webhook block."
  import Ecto.Query

  alias Druzhok.Telegram.Webhook

  # Use exactly the webhook's slot and namespace rules in the adjacent block.
  # IDs above 999 reuse slots only on their own 10.78.x.y address.
  def port(bot), do: app_port(Webhook.port(bot))
  def running_port(bot), do: app_port(Webhook.running_port(bot))
  defp app_port(nil), do: nil
  defp app_port(webhook_port), do: webhook_port + 1000

  # Refuse before provisioning a partner account if the next id has no slot.
  def check_next(isolation) do
    seq =
      Druzhok.Repo.one(from(s in "sqlite_sequence", where: s.name == "instances", select: s.seq)) ||
        0

    if port(Map.put(isolation, :id, seq + 1)), do: :ok, else: {:error, :no_slots}
  end

  def key, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  def cleanup?(id),
    do: Druzhok.Repo.exists?(from(c in "app_cleanup", where: c.instance_id == ^id))

  def env(%{api_server_key: key} = bot, base) when is_binary(key) do
    if port(bot) && (bot.app_account_id || cleanup?(bot.id)) do
      %{
        "API_SERVER_ENABLED" => "true",
        "API_SERVER_KEY" => key,
        "API_SERVER_HOST" =>
          if(Druzhok.BotNet.isolate?(bot), do: Druzhok.BotNet.addr(bot), else: "127.0.0.1"),
        "API_SERVER_PORT" => to_string(port(bot)),
        "DRUZHOK_APP_DELIVERY" => "1",
        "DRUZHOK_APP_DELIVERY_URL" => String.replace_suffix(base, "/v1", "/hooks/app-delivery")
      }
    else
      %{}
    end
  end

  def env(_, _), do: %{}
end
