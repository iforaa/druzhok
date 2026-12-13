defmodule Druzhok.AppPort do
  @moduledoc "Private Hermes API listener. Reserve 21000–21999 alongside the webhook block."
  import Ecto.Query

  def port(%{id: id}) when id in 1..999, do: 21_000 + id
  def port(_), do: nil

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
