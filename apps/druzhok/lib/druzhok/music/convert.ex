defmodule Druzhok.Music.Convert do
  @moduledoc """
  The owner's recording made into a Mureka reference: any voice note or audio
  file in, mp3 mono 44.1 kHz of 32 to 60 s out (`ops/audio-convert`, which
  decides the input's format from its first bytes and loops a short one).

  A job is `<jobs root>/<32 random>/{in/input,out/}`, the input written as a
  file (an M4A with its index at the end needs seeking). `Runner.Systemd` in
  prod hands it to `cleo-audio` and runs ffmpeg in docs-convert's sandbox;
  `Runner.Local` in dev and tests runs the script's `--inner` part as the
  developer. Druzhok reads only a plain `out/reference.mp3` (never a link) and
  always deletes the job dir; what a crash left is swept once per boot of
  druzhok.service.
  """

  require Logger

  # Mureka takes up to 10 MB; 60 s at 128 kbit/s is under 1 MB.
  @max_output_bytes 10 * 1024 * 1024
  # The unit's MemoryMax plus room for the bots.
  @min_free_mb 400

  @doc """
  `{:ok, mp3}` or `{:error, :unreadable | :timeout | :unavailable | :busy}`:
  at most 2 at a time (`Slots`), and only with `MemAvailable` ≥ 400 MB.
  """
  def run(bytes) when is_binary(bytes) do
    __MODULE__.Slots.run(fn ->
      free = Druzhok.MemInfo.available_mb(opt(:meminfo_path, nil))
      if free && free < @min_free_mb, do: {:error, :busy}, else: convert(bytes)
    end)
  end

  defp convert(bytes) do
    with {:ok, job} <- make_job(bytes) do
      try do
        case runner().run(job) do
          {:ok, out} -> read_output(job, out)
          {:error, :failed} -> {:error, :unreadable}
          {:error, reason} -> {:error, reason}
        end
      after
        remove_job(job)
      end
    end
  end

  defp make_job(bytes) do
    job = Path.join(jobs_root(), random_id())

    with :ok <- File.mkdir(job),
         :ok <- File.chmod(job, 0o700),
         :ok <- File.mkdir(Path.join(job, "in")),
         :ok <- File.mkdir(Path.join(job, "out")),
         :ok <- File.write(Path.join([job, "in", "input"]), bytes, [:exclusive]) do
      {:ok, job}
    else
      {:error, reason} ->
        Logger.error("[music] cannot make an audio job dir under #{jobs_root()}: #{inspect(reason)}")
        File.rm_rf(job)
        {:error, :unavailable}
    end
  end

  # The converter ran as another user and wrote this dir, which the wrapper has
  # handed back; nothing of it runs any more, so what lstat says now holds.
  defp read_output(job, out) do
    expected = Path.join([job, "out", "reference.mp3"])

    with true <- out == expected,
         {:ok, %File.Stat{type: :directory}} <- File.lstat(Path.join(job, "out")),
         {:ok, %File.Stat{type: :regular, size: size}} when size > 0 and size <= @max_output_bytes <-
           File.lstat(expected),
         {:ok, mp3} <- File.read(expected) do
      {:ok, mp3}
    else
      _ ->
        Logger.warning("[music] unusable audio result in #{Path.basename(job)}")
        {:error, :unreadable}
    end
  end

  defp remove_job(job) do
    case File.rm_rf(job) do
      {:ok, _} ->
        :ok

      {:error, _, _} ->
        r = runner()
        if function_exported?(r, :cancel, 1), do: r.cancel(job)

        case File.rm_rf(job) do
          {:ok, _} -> :ok
          {:error, reason, file} -> Logger.error("[music] cannot delete #{file}: #{inspect(reason)}")
        end
    end
  end

  @doc "Delete every job dir left under the jobs root (druzhok.service's boot)."
  def sweep do
    root = jobs_root()

    case File.ls(root) do
      {:ok, entries} ->
        r = runner()

        Enum.each(entries, fn entry ->
          job = Path.join(root, entry)
          if function_exported?(r, :cancel, 1), do: r.cancel(job)
          File.rm_rf(job)
        end)

        if entries != [], do: Logger.warning("[music] swept #{length(entries)} audio job dir(s) left in #{root}")

      {:error, :enoent} ->
        if runner() != Druzhok.Music.Convert.Runner.Systemd, do: File.mkdir_p(root)

      {:error, reason} ->
        Logger.error("[music] cannot read #{root}: #{inspect(reason)}")
    end

    :ok
  end

  def jobs_root do
    root = opt(:jobs_root, nil) || Path.join(System.tmp_dir!(), "druzhok-audio-jobs")
    if runner() != Druzhok.Music.Convert.Runner.Systemd, do: File.mkdir_p(root)
    root
  end

  def runner, do: opt(:runner, Druzhok.Music.Convert.Runner.Local)

  # 24 random bytes: 32 characters of [A-Za-z0-9_-], what the wrapper accepts.
  defp random_id, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  @doc false
  def opt(key, default), do: Keyword.get(Application.get_env(:druzhok, :audio_convert, []), key, default)
end

defmodule Druzhok.Music.Convert.Runner do
  @moduledoc "Runs one conversion: `job/in/input` → `job/out/reference.mp3`."

  require Logger

  @callback run(job :: Path.t()) :: {:ok, Path.t()} | {:error, :failed | :timeout | :unavailable}
  @callback cancel(job :: Path.t()) :: :ok
  @optional_callbacks cancel: 1

  @doc false
  # Maps the script's exit (0 path, 3 failed, 4 timeout, else unavailable).
  def result(:timeout, _wrapper), do: {:error, :timeout}

  def result({:error, e}, wrapper) do
    Logger.error("[music] cannot run #{wrapper}: #{inspect(e)}")
    {:error, :unavailable}
  end

  def result({out, 0}, _wrapper), do: {:ok, out |> String.trim() |> String.split("\n") |> List.last()}

  def result({out, 3}, _wrapper) do
    Logger.warning("[music] audio conversion failed: #{String.slice(out, 0, 300)}")
    {:error, :failed}
  end

  def result({_out, 4}, _wrapper), do: {:error, :timeout}

  def result({out, status}, wrapper) do
    Logger.error("[music] #{wrapper} exited #{status}: #{String.slice(out, 0, 300)}")
    {:error, :unavailable}
  end
end

defmodule Druzhok.Music.Convert.Runner.Systemd do
  @moduledoc """
  `sudo -n /usr/local/lib/druzhok/audio-convert <job>` (`ops/audio-convert`);
  `audio-convert --stop <job>` stops the job's unit.
  """

  @behaviour Druzhok.Music.Convert.Runner

  require Logger

  @wrapper "/usr/local/lib/druzhok/audio-convert"
  # The unit's own limit is 60 s; this only guards against a hung sudo.
  @timeout_ms 90_000
  @stop_timeout_ms 30_000

  @impl true
  def run(job) do
    Druzhok.Docs.Runner.cmd("sudo", ["-n", wrapper(), job], @timeout_ms)
    |> Druzhok.Music.Convert.Runner.result(wrapper())
  end

  @impl true
  def cancel(job) do
    case Druzhok.Docs.Runner.cmd("sudo", ["-n", wrapper(), "--stop", job], @stop_timeout_ms) do
      {_, 0} -> :ok
      other -> Logger.error("[music] could not stop #{Path.basename(job)}: #{inspect(other)}")
    end

    :ok
  end

  defp wrapper, do: Druzhok.Music.Convert.opt(:wrapper, @wrapper)
end

defmodule Druzhok.Music.Convert.Runner.Local do
  @moduledoc """
  Dev and tests: `<script> --inner <job>` as the developer, unsandboxed
  (`config :druzhok, :audio_convert, script:`, default the repo's
  `ops/audio-convert`; tests point it at a stub). Set `AUDIO_CONVERT_FFMPEG`
  and `AUDIO_CONVERT_FFPROBE` when ffmpeg is not in /usr/bin.
  """

  @behaviour Druzhok.Music.Convert.Runner

  @timeout_ms 60_000

  @impl true
  def run(job) do
    script = Druzhok.Music.Convert.opt(:script, Path.expand("../../../../../ops/audio-convert", __DIR__))

    Druzhok.Docs.Runner.cmd(script, ["--inner", job], @timeout_ms)
    |> Druzhok.Music.Convert.Runner.result(script)
  end
end

defmodule Druzhok.Music.Convert.Slots do
  @moduledoc """
  At most 2 recording conversions at a time on the box (each a 256 MB unit in
  system-hermes.slice, beside the bots). A caller waits up to 60 s for a slot,
  then gives up (`:busy`): the song fails «не началась» rather than outliving
  the 8 min a submitting row may take. A slot is released when its holder says
  so or dies.
  """

  use GenServer

  @slots 2
  @wait_ms 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Runs `fun` in a slot: its result, or `{:error, :busy}` after the wait."
  def run(fun) do
    wait = Druzhok.Music.Convert.opt(:slot_wait_ms, @wait_ms)

    case acquire(wait) do
      :ok ->
        try do
          fun.()
        after
          GenServer.cast(__MODULE__, {:release, self()})
        end

      :busy ->
        {:error, :busy}
    end
  end

  defp acquire(wait) do
    GenServer.call(__MODULE__, :acquire, wait)
  catch
    :exit, {:timeout, _} ->
      # Out of the line, or given back if granted just now.
      GenServer.cast(__MODULE__, {:release, self()})
      :busy

    :exit, _ ->
      :busy
  end

  @impl true
  def init(nil), do: {:ok, %{holders: %{}, waiting: :queue.new()}}

  @impl true
  def handle_call(:acquire, {pid, _} = from, state) do
    if map_size(state.holders) < slots(),
      do: {:reply, :ok, grant(state, pid)},
      else: {:noreply, %{state | waiting: :queue.in(from, state.waiting)}}
  end

  @impl true
  def handle_cast({:release, pid}, state), do: {:noreply, state |> drop(pid) |> next()}

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state), do: {:noreply, state |> drop(pid) |> next()}

  defp grant(state, pid) do
    ref = Process.monitor(pid)
    %{state | holders: Map.put(state.holders, pid, ref)}
  end

  defp drop(state, pid) do
    {ref, holders} = Map.pop(state.holders, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    waiting = :queue.filter(fn {p, _} -> p != pid end, state.waiting)
    %{state | holders: holders, waiting: waiting}
  end

  defp next(state) do
    if map_size(state.holders) < slots() do
      case :queue.out(state.waiting) do
        {{:value, {pid, _} = from}, rest} ->
          GenServer.reply(from, :ok)
          next(grant(%{state | waiting: rest}, pid))

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  defp slots, do: Druzhok.Music.Convert.opt(:slots, @slots)
end
