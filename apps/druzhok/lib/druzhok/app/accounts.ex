defmodule Druzhok.App.Accounts do
  @moduledoc "App bot admission, cabinet pairing and the gateway deletion callback."
  import Ecto.Query
  alias Druzhok.{AppPort, BotManager, Instance, Repo, Settings}
  alias Druzhok.App.Identity

  def bot(account),
    do: Repo.get_by(Instance, app_account_id: account, active: true, delete_requested: false)

  def me(nil), do: %{bot: nil}

  def me(b) do
    state =
      cond do
        b.start_seq != b.applied_seq or b.start_failures > 0 -> "waking"
        b.sleeping -> "asleep"
        true -> "awake"
      end

    telegram = if b.telegram_token, do: %{username: Druzhok.Telegram.Addressed.username(b)}

    %{
      bot: %{
        display_name: b.display_name || "Клео",
        state: state,
        telegram: telegram,
        limit: limit(b)
      }
    }
  end

  defp limit(b) do
    case Druzhok.Ruoc.balance(b.ruoc_api_key, receive_timeout: 5000) do
      {:ok, %{limits: %{} = l, balance_nanorub: balance}} ->
        full = Enum.filter([l.session, l.weekly], &(&1.used_percent >= 100))
        exhausted = full != [] and (not l.overflow or balance <= 0)
        resets = for w <- full, w.resets_at, do: w.resets_at

        %{
          session: l.session,
          weekly: l.weekly,
          exhausted: exhausted,
          exhausted_until: if(exhausted and resets != [], do: Enum.max(resets, DateTime))
        }

      _ ->
        nil
    end
  end

  def create(account) do
    Identity.lock(account, fn ->
      :global.trans({{__MODULE__, :create}, self()}, fn ->
        cond do
          Identity.deleted?(account) ->
            {:error, :invalid_key}

          Repo.get_by(Instance, app_account_id: account) ->
            {:error, :bot_exists}

          Settings.bot_creation_closed?() ->
            {:error, :creation_closed}

          Repo.aggregate(from(i in Instance, where: i.ruoc_partner == "app"), :count) >=
              Settings.positive_int("app_bot_cap", 20) ->
            {:error, :no_slots}

          Repo.exists?(
            from(s in "sqlite_sequence", where: s.name == "instances" and s.seq >= 999)
          ) ->
            {:error, :no_slots}

          true ->
            provision(account)
        end
      end)
    end)
  end

  defp provision(account) do
    name = "app-" <> Base.encode32(:crypto.strong_rand_bytes(5), case: :lower)

    case BotManager.create(name, app_account_id: account, display_name: "Клео") do
      {:ok, _} ->
        {:ok, _} = BotManager.start(name)
        {:ok, %{ok: true}}

      {:error, :name_taken} ->
        provision(account)

      {:error, :ruoc_quota} ->
        {:error, :no_slots}

      _ ->
        {:error, :unavailable}
    end
  end

  def issue(b) do
    :global.trans({{__MODULE__, :codes}, self()}, fn ->
      code = unique_code()
      expires = System.system_time(:second) + 600

      Repo.insert_all(
        "app_link_codes",
        [%{instance_id: b.id, code_hash: Identity.hash(code), expires_at: expires, used_at: nil}],
        on_conflict: {:replace, [:code_hash, :expires_at, :used_at]},
        conflict_target: [:instance_id]
      )

      %{code: code, expires_at: DateTime.from_unix!(expires)}
    end)
  end

  defp unique_code do
    code =
      :crypto.strong_rand_bytes(16)
      |> :binary.decode_unsigned()
      |> rem(100_000_000)
      |> Integer.to_string()
      |> String.pad_leading(8, "0")

    if Repo.exists?(from(c in "app_link_codes", where: c.code_hash == ^Identity.hash(code))),
      do: unique_code(),
      else: code
  end

  def link(account, code) do
    Identity.lock(account, fn ->
      :global.trans({{__MODULE__, :codes}, self()}, fn ->
        now = System.system_time(:second)
        attempts = Enum.filter(Identity.get(:attempts) || [], fn {_, at} -> at > now - 3600 end)

        cond do
          Identity.deleted?(account) ->
            {:error, :invalid_key}

          Repo.get_by(Instance, app_account_id: account) ->
            {:error, :bot_exists}

          Identity.get(:blocked) || Enum.count(attempts, &(elem(&1, 0) == account)) >= 5 ->
            {:error, :too_many_attempts}

          true ->
            case redeem(account, code, now) do
              {:error, :bad_code} = bad ->
                Identity.put(:attempts, [{account, now} | attempts], 3600)

                if length(attempts) >= 199 do
                  Identity.put(:blocked, true, 3600)

                  Task.start(fn ->
                    Druzhok.DiskCheck.tell_operator(
                      "КлеоХаб: 200 неверных кодов. Привязка отключена на час."
                    )
                  end)
                end

                bad

              other ->
                other
            end
        end
      end)
    end)
  end

  defp redeem(account, code, now) when is_binary(code) and byte_size(code) == 8 do
    Repo.transaction(
      fn ->
        b =
          Repo.one(
            from(c in "app_link_codes",
              join: i in Instance,
              on: i.id == c.instance_id,
              where:
                c.code_hash == ^Identity.hash(code) and is_nil(c.used_at) and c.expires_at > ^now and
                  i.active and not i.delete_requested and not is_nil(i.telegram_token),
              select: i
            )
          )

        cond do
          is_nil(b) ->
            Repo.rollback(:bad_code)

          b.app_account_id ->
            Repo.rollback(:bot_linked)

          AppPort.cleanup?(b.id) ->
            Repo.rollback(:waking)

          is_nil(AppPort.port(b)) ->
            Repo.rollback(:no_slots)

          true ->
            Repo.update_all(rows("app_link_codes", b), set: [used_at: now])

            Repo.update!(
              Ecto.Changeset.change(b, app_account_id: account, api_server_key: AppPort.key())
            )

            {:ok, _} = BotManager.restart(b.name)
            %{ok: true}
        end
      end,
      mode: :immediate
    )
  end

  defp redeem(_, _, _), do: {:error, :bad_code}

  def rows(table, b), do: from(r in table, where: r.instance_id == ^b.id)

  def unlink(account) do
    Identity.lock(account, fn ->
      {:ok, result} =
        Repo.transaction(
          fn ->
            result =
              case Repo.get_by(Instance, app_account_id: account) do
                nil -> previous_deletion(account)
                b -> detach(b)
              end

            Identity.drop(account)
            result
          end,
          mode: :immediate
        )

      result
    end)
  end

  defp previous_deletion(account) do
    case Repo.one(
           from(d in "gateway_deletions",
             where: d.account_hash == ^Identity.hash(account),
             select: d.bot_account_id
           )
         ) do
      nil -> %{result: "none"}
      id -> %{result: "deleting", bot_account_id: id}
    end
  end

  defp detach(%{telegram_token: nil} = b) do
    Repo.insert_all(
      "gateway_deletions",
      [%{account_hash: Identity.hash(b.app_account_id), bot_account_id: b.ruoc_account_id}],
      on_conflict: :nothing
    )

    Repo.delete_all(rows("app_push_tokens", b))
    :ok = BotManager.delete(b.name)
    %{result: "deleting", bot_account_id: b.ruoc_account_id}
  end

  defp detach(b) do
    sessions = Repo.all(from(s in rows("app_sessions", b), select: s.session_id))
    # A user can delete the only side chat before ever opening main. Its
    # reminders still belong to this link. Empty is a jobs-only cleanup row.
    sessions = if sessions == [], do: [""], else: sessions
    now = System.system_time(:second)

    Repo.insert_all(
      "app_cleanup",
      Enum.map(sessions, &%{instance_id: b.id, session_id: &1, created_at: now})
    )

    for table <- ~w(app_sessions app_push_tokens app_link_codes app_runs app_paused_jobs),
        do: Repo.delete_all(rows(table, b))

    Repo.update!(
      Ecto.Changeset.change(b,
        app_account_id: nil,
        app_main_session: nil,
        app_consent: true,
        app_voice_replies: false
      )
    )

    %{result: "unlinked"}
  end
end
