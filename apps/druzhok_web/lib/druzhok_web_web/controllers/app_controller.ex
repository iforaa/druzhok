defmodule DruzhokWebWeb.AppController do
  use DruzhokWebWeb, :controller
  alias Druzhok.App.Accounts
  alias DruzhokWebWeb.Plugs.{AppAuth, PanelAuth}

  def code(conn, _) do
    if System.system_time(:second) - conn.assigns.auth_date > 600 do
      PanelAuth.error(conn, 401, "init_stale", "Откройте кабинет заново")
    else
      conn
      |> put_resp_header("cache-control", "no-store")
      |> json(Accounts.issue(conn.assigns.instance))
    end
  end

  def unlink(conn, %{"account_id" => id}) when is_binary(id) and id != "",
    do: json(conn, Accounts.unlink(id))

  def unlink(conn, _), do: AppAuth.error(conn, :invalid_request)
  def me(conn, _), do: json(conn, Accounts.me(conn.assigns.instance))
  def create(conn, _), do: respond(conn, Accounts.create(conn.assigns.account_id))
  def link(conn, p), do: respond(conn, Accounts.link(conn.assigns.account_id, p["code"]))

  defp respond(conn, {:ok, body}), do: json(conn, body)
  defp respond(conn, {:error, type}) when is_atom(type), do: AppAuth.error(conn, type)
  defp respond(conn, _), do: AppAuth.error(conn, :unavailable)
end
