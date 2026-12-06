defmodule Druzhok.Panel.Storage do
  @moduledoc """
  The panel's «Файлы» page (bot storage spec D2.2–D2.3, contract C1): what
  takes the bot's space, one workspace folder at a time, and the owner's two
  actions on an entry, delete and «Прислать в чат».

  Sizes come from one `druzhok-ctl exec` as the bot's uid (`Panel.Lister`'s
  route and reasons: a race the bot makes reaches only what it could read
  itself): `du -sk` (allocated blocks) on each entry of the folder, then on the
  fixed kinds, all under a 5 s `timeout`. Entries come first, so a cut run
  loses kinds, never the folder; a cut run is `partial`. Names starting with
  `.` or `_` are not listed (`TenantFiles.valid_segments?/1` refuses them),
  nor links and other non-files; their space is in the folder's own size.

  Deletes and reads go through `TenantFiles` (tenant-fs as the bot, a link
  never followed). Nothing here wakes the bot or enters `Druzhok.Inflight`.
  """

  require Logger

  alias Druzhok.{BotManager, DiskCheck, DiskLimit, Instance, Repo, TenantFiles}
  alias Druzhok.Telegram.API

  @max_entries 200
  @timeout_s 5
  # Telegram takes 50 MB from a bot; the panel's limit is tenant-fs's read cap.
  @max_send 16 * 1024 * 1024

  # $1 is the folder below workspace/ ("" for workspace itself); never
  # interpolated. Records: `e <type> <kb> <bytes> <name>`, `E` after the
  # entries, then at the workspace only `k <kb> <path>`, `Z` at the end, each
  # ended by NUL. Kept to POSIX sh and coreutils so the root image runs it, and
  # macOS for the tests. No `${…}` anywhere: systemd-run (druzhok-ctl exec)
  # expands those in its arguments before sh sees them (`script_test`).
  @script ~S"""
  p=$1
  if [ -n "$p" ]; then
    if [ -L "$p" ] || [ ! -d "$p" ]; then printf 'X\0'; exit 0; fi
  else
    p=.
  fi
  (
    cd -P -- "$p" 2>/dev/null || exit 0
    for e in *; do
      case "$e" in _*) continue ;; esac
      if [ -L "$e" ]; then continue; elif [ -d "$e" ]; then t=d; elif [ -f "$e" ]; then t=f; else continue; fi
      s=$(du -sk -- "$e" 2>/dev/null | cut -f1)
      [ -n "$s" ] || s=0
      b=0
      if [ "$t" = f ]; then b=$({ wc -c < "$e"; } 2>/dev/null | tr -dc 0-9); [ -n "$b" ] || b=0; fi
      printf 'e %s %s %s %s\0' "$t" "$s" "$b" "$e"
    done
  )
  printf 'E\0'
  if [ "$p" = . ]; then
    for k in ../cache ../sessions ../mnemosyne ../memories ../state.db ../state.db-wal ../state.db-shm .; do
      if [ -L "$k" ] || [ ! -e "$k" ]; then continue; fi
      s=$(du -sk -- "$k" 2>/dev/null | cut -f1)
      [ -n "$s" ] || s=0
      printf 'k %s %s\0' "$s" "$k"
    done
  fi
  printf 'Z\0'
  """

  @doc false
  def script, do: @script

  @kinds %{
    "." => :files_kb,
    "../cache" => :temporary_kb,
    "../sessions" => :history_kb,
    "../state.db" => :history_kb,
    "../state.db-wal" => :history_kb,
    "../state.db-shm" => :history_kb,
    "../mnemosyne" => :memory_kb,
    "../memories" => :memory_kb
  }

  @doc """
  `path` (below `workspace/`, `/`-separated) as segments, `{:ok, []}` for
  the workspace itself, or `:error`.
  """
  def segments(path) when path in [nil, ""], do: {:ok, []}

  def segments(path) when is_binary(path) and byte_size(path) <= 4096 do
    segs = String.split(path, "/")
    if TenantFiles.valid_segments?(segs), do: {:ok, segs}, else: :error
  end

  def segments(_), do: :error

  @doc """
  C1 for folder `segs` of the workspace, after a live check run inside
  DiskCheck's own process (`check_now/1`): the row's reading and state are
  current, and a notice it sends is never sent twice beside the timer's.
  `{:ok, map}` or `:not_found` (no such real folder).
  """
  def view(%Instance{} = inst, segs) do
    if DiskCheck.check_now(inst.name) == :not_running, do: DiskCheck.live(inst)
    inst = Repo.get(Instance, inst.id) || inst

    case sizes(inst, Enum.join(segs, "/")) do
      :not_found -> :not_found
      {:ok, s} -> {:ok, c1(inst, segs, s)}
    end
  end

  @doc "Parses the script's output: `{:ok, %{entries, kinds, complete}}` or `:not_found`."
  def parse(out) when is_binary(out) do
    # The last piece has no NUL after it: a record cut by the timeout, or "".
    recs = out |> String.split("\0") |> Enum.drop(-1)

    if "X" in recs do
      :not_found
    else
      acc =
        Enum.reduce(recs, %{entries: [], kinds: %{}, listed: false, complete: false}, fn rec, acc ->
          case String.split(rec, " ", parts: 5) do
            # A name that is not UTF-8 (an old zip's cp866) cannot go out as
            # JSON, nor come back as a path: not listed, counted in its folder.
            ["e", t, kb, bytes, name] when t in ["d", "f"] and name != "" ->
              if String.valid?(name), do: entry(acc, kb, bytes, name, t), else: acc

            ["k", kb, path] ->
              case {Integer.parse(kb), @kinds[path]} do
                {{kb, ""}, kind} when kind != nil ->
                  %{acc | kinds: Map.update(acc.kinds, kind, kb, &(&1 + kb))}

                _ ->
                  acc
              end

            ["E"] ->
              %{acc | listed: true}

            ["Z"] ->
              %{acc | complete: true}

            _ ->
              acc
          end
        end)

      {:ok, acc}
    end
  end

  defp entry(acc, kb, bytes, name, t) do
    with {kb, ""} <- Integer.parse(kb), {bytes, ""} <- Integer.parse(bytes) do
      %{acc | entries: [%{name: name, dir: t == "d", size_kb: kb, bytes: bytes} | acc.entries]}
    else
      _ -> acc
    end
  end

  defp sizes(inst, rel) do
    out =
      case Application.get_env(:druzhok, :panel_sizer) do
        {m, f} -> apply(m, f, [inst.name, rel])
        nil -> run(inst, rel)
      end

    parse(out)
  rescue
    e ->
      Logger.warning("[panel] sizes of #{inst.name} failed: #{Exception.message(e)}")
      {:ok, %{entries: [], kinds: %{}, listed: false, complete: false}}
  end

  defp run(inst, rel) do
    {out, _code} =
      if Application.get_env(:druzhok, :host) == Druzhok.Host.Systemd do
        args = ["-k", "1", Integer.to_string(@timeout_s), "/bin/sh", "-c", @script, "sh", rel]
        Druzhok.Host.exec(inst.name, ["/usr/bin/timeout" | args])
      else
        dir = Path.join(BotManager.tenant_dir(inst.name), "workspace")
        System.cmd("/bin/sh", ["-c", @script, "sh", rel], cd: dir)
      end

    out
  end

  defp c1(inst, segs, s) do
    kinds = Map.new(~w(files_kb temporary_kb history_kb memory_kb)a, &{&1, Map.get(s.kinds, &1, 0)})
    kinds = Map.update!(kinds, :files_kb, &max(&1, if(segs == [], do: sum(s.entries), else: 0)))
    counted = kinds |> Map.values() |> Enum.sum()
    reading = shown_reading(inst)
    used = (reading && reading.used_kb) || counted
    sorted = Enum.sort_by(s.entries, & &1.size_kb, :desc)

    %{
      used_kb: used,
      limit_kb: reading && reading.limit_kb,
      state: if(reading && reading.limit_kb, do: state(inst), else: "ok"),
      checked_at: inst.disk_checked_at,
      # A cut run counted only some kinds: the rest is not "other".
      kinds: Map.put(kinds, :other_kb, if(s.complete, do: max(used - counted, 0), else: 0)),
      path: Enum.join(segs, "/"),
      entries:
        sorted
        |> Enum.take(@max_entries)
        |> Enum.map(fn e ->
          %{
            name: e.name,
            dir: e.dir,
            size_kb: e.size_kb,
            sendable: not e.dir and e.bytes <= @max_send
          }
        end),
      # A folder is whole once its entries are; the workspace once its kinds are too.
      partial: not if(segs == [], do: s.complete, else: s.listed) or length(sorted) > @max_entries
    }
  end

  defp sum(entries), do: entries |> Enum.map(& &1.size_kb) |> Enum.sum()

  # The row's last reading as the owner is shown it; nil before any.
  defp shown_reading(%Instance{disk_used_kb: used} = inst) when is_integer(used) do
    r =
      DiskLimit.shown(
        %{
          used_kb: used,
          limit_kb: inst.disk_limit_kb,
          files: inst.disk_files,
          file_limit: inst.disk_file_limit
        },
        inst
      )

    %{used_kb: r.used_kb, limit_kb: if(is_integer(r.limit_kb) and r.limit_kb > 0, do: r.limit_kb)}
  end

  defp shown_reading(_inst), do: nil

  defp state(%Instance{disk_warned: "full"}), do: "full"
  defp state(%Instance{disk_warned: "80"}), do: "warn"
  defp state(_inst), do: "ok"

  @doc """
  Deletes the entry at `segs` (a file, or a folder with all in it) and returns
  C1 for its folder. Refused: the workspace itself (`:refused_root`),
  `sites` and anything below it (`:refused_sites`: the bot manages its site
  sources), a link (`:refused_link`). `:not_found` when nothing is there.
  """
  def delete(%Instance{}, []), do: {:error, :refused_root}
  def delete(%Instance{}, ["sites" | _]), do: {:error, :refused_sites}

  def delete(%Instance{} = inst, segs) do
    dir = BotManager.tenant_dir(inst.name)
    path = ["workspace" | segs]

    result =
      case TenantFiles.lstat(dir, path) do
        {:ok, %{type: :symlink}} -> {:error, :refused_link}
        {:ok, %{type: :regular}} -> TenantFiles.delete(dir, path)
        {:ok, %{type: _}} -> TenantFiles.rm_tree(dir, path)
        {:error, :enoent} -> :not_found
        {:error, :not_a_directory} -> {:error, :refused_link}
        {:error, _} = error -> error
      end

    case result do
      :ok ->
        Logger.info("[panel] #{inst.name}: the owner deleted a workspace entry")
        parent = Enum.drop(segs, -1)

        case view(inst, parent) do
          {:ok, c1} -> {:ok, c1}
          :not_found -> view(inst, [])
        end

      other ->
        other
    end
  rescue
    e in [TenantFiles.Error] -> {:error, {:tenant_fs, Exception.message(e)}}
  end

  @doc """
  Sends the regular file at `segs` to the owner's chat through the bot's
  token, as a document. `:ok`, `:not_found` (nothing there, not a regular
  file, a link on the way), `{:error, :too_large}` (over 16 MB),
  `{:error, :telegram}` (refused or unreadable answer), `{:error, :no_owner}`
  or `{:error, {:tenant_fs, message}}`.
  """
  def send(%Instance{}, []), do: :not_found

  def send(%Instance{telegram_token: token, owner_telegram_id: owner} = inst, segs)
      when is_binary(token) and token != "" and is_integer(owner) do
    case TenantFiles.read(BotManager.tenant_dir(inst.name), ["workspace" | segs], @max_send) do
      {:ok, %{truncated: true}} ->
        {:error, :too_large}

      {:ok, %{bytes: bytes}} ->
        upload = {:upload, bytes, List.last(segs), "application/octet-stream"}

        case API.send_document(token, owner, upload) do
          {:ok, _} ->
            Logger.info("[panel] #{inst.name}: sent a workspace file to the owner (#{byte_size(bytes)} bytes)")
            :ok

          {:error, why} ->
            Logger.warning("[panel] #{inst.name}: Telegram refused the file: #{inspect(why) |> String.slice(0, 200)}")
            {:error, :telegram}
        end

      _ ->
        :not_found
    end
  rescue
    e in [TenantFiles.Error] ->
      {:error, {:tenant_fs, Exception.message(e)}}

    # A reply that is not JSON (Jason.decode! in the API).
    e in [Jason.DecodeError] ->
      Logger.warning("[panel] #{inst.name}: Telegram's answer unreadable: #{Exception.message(e)}")
      {:error, :telegram}
  end

  def send(%Instance{}, _segs), do: {:error, :no_owner}
end
