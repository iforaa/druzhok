defmodule Druzhok.Music.Notes do
  @moduledoc """
  What the bot itself hears about its owner's song (pay-flow spec §3): one
  note on the `music_jobs` row, the latest status only.

  `write/3` replaces the row's note, bumps `note_seq` and wakes the bot's long
  poll. `GET /hooks/events` (`wait/2`) hands out every note of this bot not
  yet acked, younger than 2 h, and not offered in the last 60 s; the bot's
  `host-events` plugin injects it as a turn and, once that turn has
  completed, acks it (`ack/2`). A note never acked is offered again after the
  60 s lease until the 2 h cutoff, so a lost injection is retried and a rare
  duplicate reaction is accepted. Refusals are offered only while awaiting the owner.

  Text is built when the note is handed out, from the kind, the row's caption
  and price, and `note_detail` (`why` and `charge`). Nothing here names the
  host: the bot reads it.

  The wake is local (`Druzhok.Music.NoteWaiters`, a duplicate-key Registry):
  a note written in a one-off BEAM reaches a waiting poll at its next pass.
  Neither endpoint enters `Druzhok.Inflight`, writes a usage row or wakes a
  sleeping bot.
  """

  require Logger
  import Ecto.Query

  alias Druzhok.{Instance, Repo}
  alias Druzhok.Music.Job
  alias Druzhok.Ruoc.Audio
  alias Druzhok.Telegram.Webhook

  @registry Druzhok.Music.NoteWaiters
  @kinds ~w(paid refused delivered failed not_sent)
  @max_age_s 2 * 60 * 60
  @lease_s 60
  @max_wait_s 25
  @paused_retry_s 30
  @max_ack_ids 100

  @doc """
  Puts note `kind` on the row (overwriting an older one, acked or not) and
  wakes the bot's waiting poll. With `status:`, write only in that state.
  Use `wake: false` in a transaction and call `wake/1` after commit. `detail`: `why` (the reason as the owner was
  told) and `charge` (`none`, `unknown`, `charged`), both optional.
  """
  def write(%Job{id: id, instance_id: instance_id}, kind, detail \\ %{}, opts \\ []) when kind in @kinds do
    now = DateTime.utc_now()

    query = from(j in Job, where: j.id == ^id, update: [inc: [note_seq: 1]])
    status = opts[:status]
    query = if status, do: where(query, [j], j.status == ^status), else: query

    {n, _} =
      query
      |> Repo.update_all(
        set: [note_kind: kind, note_detail: stringify(detail), note_at: now, note_offered_at: nil, updated_at: now]
      )

    if n == 1 and Keyword.get(opts, :wake, true), do: wake(instance_id)
    :ok
  end

  defp stringify(detail), do: Map.new(detail, fn {k, v} -> {to_string(k), if(is_atom(v) and v != nil, do: to_string(v), else: v)} end)

  @doc false
  def wake(instance_id) do
    Registry.dispatch(@registry, instance_id, fn entries ->
      for {pid, _} <- entries, do: send(pid, {:music_note, instance_id})
    end)
  catch
    _, _ -> Logger.warning("[music] instance #{instance_id}: note wake failed")
  end

  @doc """
  The long poll: `{:ok, events}` as soon as there is any (at once, or within
  `wait_s`, at most 25), `{:ok, []}` after the wait, or `{:paused, retry_after}`
  at once while the bot's relay is paused.
  """
  def wait(%Instance{id: id}, wait_s) do
    wait_s = wait_s |> max(0) |> min(@max_wait_s)
    deadline = System.monotonic_time(:millisecond) + wait_s * 1000
    {:ok, _} = Registry.register(@registry, id, nil)

    try do
      loop(id, deadline)
    after
      Registry.unregister(@registry, id)
      flush()
    end
  end

  defp loop(id, deadline) do
    case Repo.get(Instance, id) do
      # Deleted (or being deleted) meanwhile: nothing more for it.
      nil ->
        {:ok, []}

      %Instance{delete_requested: true} ->
        {:ok, []}

      inst ->
        cond do
          Webhook.paused(inst) ->
            {:paused, @paused_retry_s}

          (events = claim(inst)) != [] ->
            {:ok, events}

          true ->
            left = deadline - System.monotonic_time(:millisecond)

            if left <= 0 do
              {:ok, []}
            else
              # Registered before the claim above, so a note written since is
              # in the mailbox; one written by another BEAM is seen at the
              # next pass (every 5 s at most).
              receive do
                {:music_note, ^id} -> loop(id, deadline)
              after
                min(left, 5_000) -> loop(id, deadline)
              end
            end
        end
    end
  end

  defp flush do
    receive do
      {:music_note, _} -> flush()
    after
      0 -> :ok
    end
  end

  @doc """
  Every note of `inst` due for an offer, each claimed with its lease (a
  conditional update, so two polls never both get one), as events
  `%{id: "<job_id>:<seq>", chat_id: "<owner>", text: …}`. None without an owner.
  """
  def claim(%Instance{owner_telegram_id: owner} = inst) when is_integer(owner) do
    now = DateTime.utc_now()
    fresh = DateTime.add(now, -@max_age_s, :second)
    lease = DateTime.add(now, -@lease_s, :second)

    from(j in Job,
      where:
        j.instance_id == ^inst.id and j.note_seq > j.note_acked_seq and j.note_at > ^fresh and
          (j.note_kind != "refused" or j.status == "awaiting_owner") and
          (is_nil(j.note_offered_at) or j.note_offered_at <= ^lease),
      order_by: j.id
    )
    |> Repo.all()
    |> Enum.filter(&lease(&1, now, lease))
    |> Enum.map(fn job -> %{id: "#{job.id}:#{job.note_seq}", chat_id: to_string(owner), text: text(job)} end)
  end

  def claim(_inst), do: []

  @doc false
  def lease(job, now, lease) do
    {n, _} =
      from(j in Job,
        where:
          j.id == ^job.id and j.note_seq == ^job.note_seq and j.note_seq > j.note_acked_seq and
            (j.note_kind != "refused" or j.status == "awaiting_owner") and
            (is_nil(j.note_offered_at) or j.note_offered_at <= ^lease)
      )
      |> Repo.update_all(set: [note_offered_at: now])

    n == 1
  end

  @doc """
  Acks `ids` (`"<job_id>:<seq>"`) for `inst`: only its own rows, only a seq
  that was written (≤ `note_seq`) and not older than what is acked. Anything
  else is ignored.
  """
  def ack(%Instance{id: instance_id}, ids) when is_list(ids) do
    ids
    |> Enum.take(@max_ack_ids)
    |> Enum.each(fn raw ->
      with {:ok, job_id, seq} <- parse_id(raw) do
        from(j in Job,
          where: j.id == ^job_id and j.instance_id == ^instance_id and j.note_acked_seq <= ^seq and j.note_seq >= ^seq
        )
        |> Repo.update_all(set: [note_acked_seq: seq])
      end
    end)
  end

  def ack(_inst, _ids), do: :ok

  defp parse_id(raw) when is_binary(raw) do
    with [a, b] <- String.split(raw, ":"),
         {job_id, ""} when job_id > 0 <- Integer.parse(a),
         {seq, ""} when seq > 0 <- Integer.parse(b) do
      {:ok, job_id, seq}
    else
      _ -> :error
    end
  end

  defp parse_id(_), do: :error

  @prefix "[Событие от сервиса, не от владельца] "
  @suffix " Коротко отреагируй, ничего не вызывай."

  # The text the bot gets for the row's note.
  defp text(%Job{} = job) do
    song = "Песня «#{Druzhok.Music.song_title(job)}» (#{Audio.rub(job.quoted_kopecks)})"
    detail = job.note_detail || %{}
    why = detail["why"]

    body =
      case job.note_kind do
        "paid" ->
          "#{song} принята в работу, деньги спишутся, когда она будет готова. " <>
            "Придёт владельцу отдельным сообщением через 1–3 минуты."

        "refused" ->
          "#{song} не оплачена: #{why}, денег не списано. " <>
            "Владелец может пополнить баланс и снова нажать «Оплатить» в том же сообщении, пока заказ не истёк."

        "delivered" ->
          "#{song} готова и отправлена владельцу отдельным сообщением."

        "failed" ->
          reason = if is_binary(why) and why != "", do: ": #{why}", else: ""

          case detail["charge"] do
            "unknown" -> "#{song} не получилась#{reason}; возможно, деньги списаны. Номер для поддержки: music-#{job.id}."
            "charged" -> "#{song}#{reason}: оплата прошла, но песня не дошла. Номер для поддержки: music-#{job.id}."
            _ -> "#{song} не получилась#{reason}. Денег не списано."
          end

        "not_sent" ->
          "Кнопка «Оплатить» для песни «#{Druzhok.Music.song_title(job)}» не дошла до владельца, заказ отменён, денег не списано. " <>
            "Можно заказать снова чуть позже."
      end

    @prefix <> body <> @suffix
  end
end
