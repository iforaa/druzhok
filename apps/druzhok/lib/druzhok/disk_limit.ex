defmodule Druzhok.DiskLimit do
  @moduledoc """
  A bot's disk limit (spec `docs/superpowers/specs/2026-11-21-bot-disk-limit-design.md`):
  an ext4 user quota on the bot's Linux user, set through `Druzhok.Host.quota/3`.

  The limit is the row's `disk_mb`, else Settings `bot_disk_mb`; the file cap
  grows with it (`bot_disk_files × disk_mb / bot_disk_mb`). With
  `bot_disk_mb=off` every bot's limit is `:off`, an override included.

  The kernel enforces more than that: `enforced/1` adds Settings
  `bot_disk_reserve_mb` (256 MB, files scaled the same way), headroom so chat
  history stays writable for a while after files fill the shown limit (bot
  storage spec, D1). The rows keep the kernel's raw reading; `shown/2` turns a
  reading into what owners see, and everything said to anyone (percentages,
  states, texts) is computed on it.

  Also the wording of usage, shared by the owner's messages, the cabinet,
  `ops/druzhok` and the disk check.
  """

  require Logger
  alias Druzhok.{Host, Instance, Repo, Settings}

  @type limit :: :off | {disk_mb :: pos_integer(), files :: pos_integer()}

  @doc "The limit `inst` should have now (a nil row is a bot with no override)."
  @spec limit(%Instance{} | nil) :: limit
  def limit(inst) do
    limit(Settings.bot_disk_mb(), Settings.bot_disk_files(), inst && inst.disk_mb)
  end

  @doc false
  # Pure, for tests: the global size and file cap, and the row's override.
  def limit(:off, _files, _override), do: :off
  def limit(mb, files, nil), do: {mb, files}

  def limit(mb, files, override) when is_integer(override) and override > 0,
    do: {override, max(div(files * override, mb), 1)}

  def limit(mb, files, _bad), do: {mb, files}

  @doc """
  The limit the kernel enforces for `inst`: `limit/1` plus the reserve,
  Settings `bot_disk_reserve_mb`; the file cap grows by the same share.
  """
  @spec enforced(%Instance{} | nil) :: limit
  def enforced(inst), do: enforced(limit(inst), Settings.bot_disk_reserve_mb())

  @doc false
  # Pure, for tests: a limit and the reserve in MB.
  def enforced(:off, _reserve), do: :off
  def enforced({mb, files}, reserve), do: {mb + reserve, files + div(files * reserve, mb)}

  @doc """
  Sets `inst`'s enforced limit on the host now. `:ok`, `:unknown` on a host
  without quotas support in druzhok (`Host.Process`), or `{:error, reason}`.
  """
  def apply(%Instance{name: name} = inst), do: set(name, enforced(inst))

  @doc """
  The enforced limit of the bot called `name`, its row read here; a bot with no
  row yet gets the default. `Host.Systemd.prepare/3` sets it on every start and wake.
  """
  def enforced_by_name(name), do: enforced(Repo.get_by(Instance, name: name))

  defp set(name, :off), do: Host.quota(name, :off, 0)
  defp set(name, {mb, files}), do: Host.quota(name, mb, files)

  # --- readings --------------------------------------------------------------

  @doc """
  How full a reading is, in percent: the higher of size and file count, over
  the limits that are set. nil when neither is (limit 0), so nothing divides.
  """
  def pct(%{} = r), do: r |> pcts() |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> nil end)

  # `[{:size | :files, pct}]` for each limit that is set.
  defp pcts(r) do
    for {kind, used, limit} <- [
          {:size, r[:used_kb], r[:limit_kb]},
          {:files, r[:files], r[:file_limit]}
        ],
        is_integer(used) and is_integer(limit) and limit > 0,
        do: {kind, used * 100 / limit}
  end

  @doc "`:size` or `:files`: which of the two is fuller (size on a tie); nil without a limit."
  def fuller(%{} = r) do
    case Enum.sort_by(pcts(r), &elem(&1, 1), :desc) do
      [] -> nil
      [{kind, _} | _] -> kind
    end
  end

  @doc "The row's last reading, raw from the kernel, as the map `pct/1` takes."
  def reading(%Instance{} = inst) do
    %{
      used_kb: inst.disk_used_kb,
      limit_kb: inst.disk_limit_kb,
      files: inst.disk_files,
      file_limit: inst.disk_file_limit
    }
  end

  @doc "The row's last reading as owners see it (`shown/2`)."
  def shown_reading(%Instance{} = inst), do: shown(reading(inst), inst)

  @doc """
  A kernel reading as owners see it. When the kernel's limits are the enforced
  ones, the reserve is taken off both (shown = kernel − reserve). When they are
  not (`matches?/2` false, which the disk check reports until disk-apply), each
  is the smaller of the kernel's and the shown limit, so no reserve is ever
  shown or granted; a kernel limit of 0 stays unlimited, and with the limit off
  the reading is the kernel's.
  """
  def shown(%{} = r, inst) when is_struct(inst, Instance) or is_nil(inst),
    do: shown(r, limit(inst))

  @doc false
  # Pure, for tests: the reading and the shown limit.
  def shown(%{} = r, {mb, files}),
    do: %{r | limit_kb: cap(r[:limit_kb], mb * 1024), file_limit: cap(r[:file_limit], files)}

  def shown(%{} = r, :off), do: r

  defp cap(kernel, shown) when is_integer(kernel) and kernel > 0, do: min(kernel, shown)
  defp cap(kernel, _shown), do: kernel

  @doc """
  Whether a reading's kernel limits are what the settings say they should be
  (`enforced/1`). A limit of 0 is "none": it matches only `:off`.
  """
  def matches?(%{} = r, inst) do
    case enforced(inst) do
      :off -> r[:limit_kb] in [0, nil] and r[:file_limit] in [0, nil]
      enforced -> limits_are?(r, enforced)
    end
  end

  defp limits_are?(r, {mb, files}), do: r[:limit_kb] == mb * 1024 and r[:file_limit] == files

  @doc """
  KB of the reserve still free in a kernel reading, between 0 and the reserve:
  what the bot can still write past its shown limit. nil when the reading does
  not carry the enforced limits (no reserve on the disk yet) or there is none.
  """
  def reserve_free_kb(%{} = r, inst) do
    with {mb, _} <- limit(inst),
         true <- matches?(r, inst),
         reserve_kb when reserve_kb > 0 <- r.limit_kb - mb * 1024,
         used when is_integer(used) <- r.used_kb do
      (r.limit_kb - used) |> max(0) |> min(reserve_kb)
    else
      _ -> nil
    end
  end

  @doc """
  One line for the owner, from the row: whichever of size and file count is
  fuller, «245 МБ из 1 ГБ» or «85 000 файлов из 100 000». nil before the
  first check and for a bot without a limit.
  """
  def usage_line(%Instance{disk_checked_at: nil}), do: nil

  def usage_line(%Instance{} = inst) do
    r = shown_reading(inst)

    case fuller(r) do
      :size -> "#{size(r.used_kb)} из #{size(r.limit_kb)}"
      :files -> "#{count(r.files)} #{files_word(r.files)} из #{count(r.file_limit)}"
      nil -> nil
    end
  end

  @doc "KB as «245 МБ» below a gigabyte, else «1 ГБ», «1,5 ГБ»."
  def size(kb) when is_integer(kb) and kb < 1024 * 1024, do: "#{div(kb + 512, 1024)} МБ"

  def size(kb) when is_integer(kb) do
    gb = Float.round(kb / (1024 * 1024), 1)

    text =
      if gb == Float.round(gb),
        do: Integer.to_string(trunc(gb)),
        else: gb |> Float.to_string() |> String.replace(".", ",")

    "#{text} ГБ"
  end

  @doc "«85 000», with a no-break space."
  def count(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1\u00A0")
    |> String.reverse()
  end

  @doc "файл / файла / файлов for `n`."
  def files_word(n) do
    case {rem(n, 10), rem(n, 100)} do
      {_, t} when t in 11..14 -> "файлов"
      {1, _} -> "файл"
      {u, _} when u in 2..4 -> "файла"
      _ -> "файлов"
    end
  end

  @doc """
  The row's reading for `ops/druzhok list`: «245 МБ/1 ГБ», «без лимита» for a
  bot with limit 0 while quotas are on, «-» when unknown.
  """
  def short(%Instance{disk_checked_at: nil}), do: "-"

  def short(%Instance{} = inst) do
    r = shown_reading(inst)

    case pct(r) do
      nil ->
        if Settings.disk_quota() == "on", do: "без лимита", else: "-"

      pct ->
        "#{size(r.used_kb || 0)}/#{size(r.limit_kb || 0)} #{trunc(pct)}%"
    end
  end
end
