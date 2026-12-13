defmodule Druzhok.App.Jobs do
  @moduledoc "Disk projection shared by job actions, consent and asynchronous unlink."
  import Ecto.Query
  import Druzhok.App.Accounts, only: [rows: 2]
  alias Druzhok.{Repo, Panel}
  alias Druzhok.App.{Chats, Hermes}

  def list(b) do
    case Panel.jobs(b) do
      %{error: _} ->
        {:error, :unavailable}

      %{jobs: jobs} ->
        {:ok,
         Enum.filter(jobs, fn job ->
           Chats.safe?(job.id) and
             (job.origin_platform == "app" or
                (is_nil(b.telegram_token) and is_nil(job.origin_platform)))
         end)}
    end
  rescue
    Druzhok.TenantFiles.Error -> {:error, :unavailable}
  end

  def change(b, id, op) do
    with {:ok, jobs} <- list(b),
         true <- Enum.any?(jobs, &(&1.id == id)),
         true <- op != :resume or b.app_consent do
      Hermes.with_awake(b, fn current ->
        case apply_job(current, id, op) do
          {:ok, _} ->
            forget(current, id)
            {:ok, %{ok: true}}

          {:error, :expired_job} ->
            {:error, :invalid_request}

          error ->
            error
        end
      end)
    else
      false -> {:error, :not_found}
      e -> e
    end
  end

  defp apply_job(b, id, :delete), do: Hermes.request(b, :delete, "/api/jobs/#{id}")

  defp apply_job(b, id, op) when op in [:pause, :resume],
    do: Hermes.request(b, :post, "/api/jobs/#{id}/#{op}", %{})

  defp forget(b, id),
    do: Repo.delete_all(from(j in rows("app_paused_jobs", b), where: j.job_id == ^id))

  def consent(b, granted) do
    unless granted do
      Repo.transaction(fn ->
        Repo.update!(Ecto.Changeset.change(b, app_consent: false))
        Repo.delete_all(rows("app_push_tokens", b))
      end)
    end

    Hermes.with_awake(b, fn current ->
      with {:ok, jobs} <- list(current),
           :ok <-
             update_consent(current, Enum.filter(jobs, &(&1.origin_platform == "app")), granted) do
        if granted, do: Repo.update!(Ecto.Changeset.change(current, app_consent: true))
        {:ok, %{ok: true}}
      end
    end)
  end

  defp update_consent(b, jobs, false) do
    each(Enum.filter(jobs, &(&1.enabled and &1.state not in ["completed", "paused"])), fn job ->
      # Remember first so a lost response cannot strand a paused job.
      Repo.insert_all("app_paused_jobs", [%{instance_id: b.id, job_id: job.id}],
        on_conflict: :nothing
      )

      apply_job(b, job.id, :pause)
    end)
  end

  defp update_consent(b, jobs, true) do
    ids = Repo.all(from(j in rows("app_paused_jobs", b), order_by: j.id, select: j.job_id))

    each(ids, fn id ->
      result = if Enum.any?(jobs, &(&1.id == id)), do: apply_job(b, id, :resume), else: {:ok, nil}

      case result do
        {status, reason} when status == :ok or reason in [:not_found, :expired_job] ->
          forget(b, id)
          {:ok, nil}

        error ->
          error
      end
    end)
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, _ ->
      case fun.(item) do
        {:ok, _} -> {:cont, :ok}
        {:error, :not_found} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # No new app link is admitted until all cleanup rows are gone. Include
  # jobs whose original side chat had already been deleted by the user.
  def cleanup(b) do
    Hermes.with_awake(b, fn current ->
      sessions = Repo.all(from(s in rows("app_cleanup", current), select: s.session_id))

      with :ok <-
             each(
               Enum.reject(sessions, &(&1 == "")),
               &Hermes.request(current, :delete, "/api/sessions/#{&1}")
             ),
           {:ok, jobs} <- list(current),
           :ok <-
             each(
               Enum.filter(jobs, &(&1.origin_platform == "app")),
               &apply_job(current, &1.id, :delete)
             ) do
        Repo.transaction(fn ->
          Repo.delete_all(rows("app_cleanup", current))

          Repo.update_all(
            from(i in Druzhok.Instance,
              where:
                i.id == ^current.id and i.active and not i.delete_requested and
                  is_nil(i.app_account_id)
            ),
            inc: [start_seq: 1]
          )
        end)

        Druzhok.Lifecycle.poke(current.id)
        :ok
      end
    end)
  end
end
