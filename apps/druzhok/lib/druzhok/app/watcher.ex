defmodule Druzhok.App.Watcher do
  @moduledoc "Scan persisted work. One slow or sleeping bot never holds up a different bot."
  use GenServer
  import Ecto.Query
  alias Druzhok.{Repo, Instance, Apns, DiskCheck}
  alias Druzhok.App.{Chats, Hermes, Identity, Jobs}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def init(_) do
    send(self(), :cleanup)
    send(self(), :poll)
    {:ok, nil}
  end

  def handle_info(:poll, state) do
    cutoff = System.system_time(:second) - 86400
    Repo.delete_all(from(r in "app_runs", where: r.started_at < ^cutoff))

    for {b, run, session} <-
          Repo.all(
            from(r in "app_runs",
              join: b in Instance,
              on: b.id == r.instance_id,
              where: r.state == "pending" and b.active and not is_nil(b.app_account_id),
              select: {b, r.run_id, r.session_id}
            )
          ) do
      once({:run, b.id, run}, fn -> poll(b, run, session) end)
    end

    Process.send_after(self(), :poll, 5000)
    {:noreply, state}
  end

  def handle_info(:cleanup, state) do
    for {b, created} <-
          Repo.all(
            from(c in "app_cleanup",
              join: b in Instance,
              on: b.id == c.instance_id,
              group_by: b.id,
              select: {b, min(c.created_at)}
            )
          ) do
      once({:cleanup, b.id}, fn ->
        if System.system_time(:second) - created > 86400 and !Identity.get({:alert, b.id}) do
          Identity.put({:alert, b.id}, true, 86400)
          DiskCheck.tell_operator("КлеоХаб: удаление чатов #{b.name} ждёт больше суток.")
        end

        Jobs.cleanup(b)
      end)
    end

    Process.send_after(self(), :cleanup, 300_000)
    {:noreply, state}
  end

  defp once(key, fun) do
    Task.Supervisor.start_child(Druzhok.App.Tasks, fn ->
      if match?({:ok, _}, Registry.register(Druzhok.Registry, key, nil)), do: fun.()
    end)
  end

  def poll(b, run, session) do
    result = Hermes.with_awake(b, &Hermes.request(&1, :get, "/v1/runs/#{run}"))

    case result do
      {:ok, %{"status" => status} = body}
      when status in ["completed", "failed", "cancelled", "interrupted"] ->
        if finish(b, run, status) and status == "completed" and
             Registry.lookup(Druzhok.App.Streams, {b.id, run}) == [] and is_binary(body["output"]) do
          Apns.notify(b, session, "Клео", body["output"])
        end

      {:error, :not_found} ->
        finish(b, run, "missing")

      _ ->
        :ok
    end
  end

  def finish(b, run, state) do
    {count, _} =
      Repo.update_all(from(r in Chats.run(b, run), where: r.state == "pending"),
        set: [state: state]
      )

    count == 1
  end
end
