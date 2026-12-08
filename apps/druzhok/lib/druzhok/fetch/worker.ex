defmodule Druzhok.Fetch.Worker do
  @moduledoc """
  The Python extraction worker (`priv/fetch-worker/worker.py`) as an Erlang
  Port: HTML or PDF bytes in, `{title, markdown}` out. One long-lived process,
  calls serialized here, `{:packet, 4}` framing with a JSON object per message.

  The worker has no network and applies no policy; it only transforms bytes
  the fetcher already read. Without a configured Python (`fetch_worker_bin`)
  every call answers `{:error, :worker_down}` and page reading is simply off.

  Under `DRUZHOK_HOST=systemd` (`config :druzhok, :fetch_sandbox`) the worker
  parses hostile pages, so it never runs as druzhok: each call starts
  `sudo -n fetch-extract <id>` (`ops/fetch-extract`), one sandboxed unit for
  that page only, and `fetch_worker_bin` only says page reading is on (its
  value is not run). That port is in stream mode: the frame is written and
  read here, so a reply's declared length is checked before anything of it is
  kept. Every call, however it ends, closes the port, kills sudo, drops what
  the port had queued, then waits for `fetch-extract --stop <id>`: a flooding
  extractor stops reaching this mailbox first, and a hijacked one never
  outlives its page. The next page starts only once the last unit is gone; if
  it cannot be confirmed gone, every call answers `:worker_down` for a minute
  and the stop is tried again. Nothing falls back to the unsandboxed worker.
  """

  # A page in flight takes up to its budget (40 s from Druzhok.Fetch) plus a
  # 5 s --stop; shutdown waits for that, so terminate/2 always stops its unit
  # rather than being killed with the unit still running.
  use GenServer, shutdown: 50_000
  require Logger

  @default_timeout 20_000
  @max_chars 200_000
  # Sandbox mode: the largest reply frame kept, the wait for --stop, and how
  # often a helper that would not start, or died before a reply, is logged.
  @max_reply 4 * 1024 * 1024
  @stop_timeout 5_000
  @down_log_ms 60_000
  # `stop_retry_ms`: how long calls are refused after a stop that failed.
  @sandbox_defaults %{
    sudo: "/usr/bin/sudo",
    helper: "/usr/local/lib/druzhok/fetch-extract",
    stop_retry_ms: 60_000
  }

  @type kind :: :html | :pdf | :text | :feed
  @type result :: {:ok, %{title: String.t(), markdown: String.t()}} | {:error, :extract_failed | :worker_down}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Turn a fetched body into markdown. Options: `charset` (the Content-Type's,
  nil when absent), `timeout` in ms for the whole wait, queue included
  (default #{@default_timeout}), `server`.
  """
  @spec extract(kind, String.t(), binary, keyword) :: result
  def extract(kind, url, body, opts \\ []) when kind in [:html, :pdf, :text, :feed] do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    request = %{kind: kind, url: url, body: body, charset: Keyword.get(opts, :charset)}
    GenServer.call(server, {:extract, request, deadline}, timeout + 1_000)
  catch
    :exit, reason ->
      Logger.warning("[fetch] worker call gave up: #{inspect(elem(reason, 0))}")
      {:error, :worker_down}
  end

  @impl true
  def init(opts) do
    bin = Keyword.get(opts, :bin, Application.get_env(:druzhok, :fetch_worker_bin))
    sandbox = Keyword.get(opts, :sandbox, Application.get_env(:druzhok, :fetch_sandbox))
    Process.flag(:trap_exit, true)

    state = %{
      bin: bin,
      port: nil,
      warned: false,
      sandbox: sandbox && Map.merge(@sandbox_defaults, Map.new(sandbox)),
      stuck: nil,
      down_until: nil,
      down_logged: nil
    }

    {:ok, open(state)}
  end

  defp open(%{bin: nil} = state), do: state
  defp open(%{sandbox: sandbox} = state) when sandbox != nil, do: state

  defp open(%{bin: bin} = state) do
    script = Path.join(Application.app_dir(:druzhok, "priv/fetch-worker"), "worker.py")

    if File.exists?(bin) and File.exists?(script) do
      port =
        Port.open({:spawn_executable, bin}, [:binary, {:packet, 4}, :exit_status, :use_stdio, args: [script]])

      %{state | port: port}
    else
      unless state.warned, do: Logger.warning("[fetch] worker not started: #{bin} or #{script} is missing")
      %{state | port: nil, warned: true}
    end
  end

  @impl true
  def handle_call({:extract, _request, _deadline}, _from, %{bin: nil} = state),
    do: {:reply, {:error, :worker_down}, state}

  def handle_call({:extract, request, deadline}, from, %{sandbox: sandbox} = state)
      when sandbox != nil do
    case unstick(state) do
      {:ok, state} ->
        if deadline - System.monotonic_time(:millisecond) <= 0 do
          Logger.warning("[fetch] dropped a request that timed out while queued")
          {:reply, {:error, :worker_down}, state}
        else
          sandboxed(request, deadline, from, state)
        end

      {:down, state} ->
        {:reply, {:error, :worker_down}, state}
    end
  end

  def handle_call({:extract, request, deadline}, from, %{port: nil} = state) do
    case open(state) do
      %{port: nil} = state -> {:reply, {:error, :worker_down}, state}
      state -> handle_call({:extract, request, deadline}, from, state)
    end
  end

  def handle_call({:extract, request, deadline}, _from, %{port: port} = state) do
    # The deadline was set when the caller enqueued; a request that waited
    # its whole budget in the mailbox is dropped, not run for nobody.
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      Logger.warning("[fetch] dropped a request that timed out while queued")
      {:reply, {:error, :worker_down}, state}
    else
      Port.command(port, encode(request))

      receive do
        {^port, {:data, reply}} ->
          {:reply, decode(reply), state}

        {^port, {:exit_status, status}} ->
          Logger.warning("[fetch] worker exited with #{status} mid-request")
          {:reply, {:error, :extract_failed}, %{state | port: nil}}
      after
        remaining ->
          Logger.warning("[fetch] worker took longer than #{remaining} ms; killing it")
          kill(port)
          {:reply, {:error, :extract_failed}, %{state | port: nil}}
      end
    end
  end

  # Closing the port only closes the pipes; a worker stuck in C code would go
  # on burning CPU beside its replacement, so the OS process is killed too.
  defp kill(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
      _ -> :ok
    end

    Port.close(port)
  catch
    _, _ -> :ok
  end

  # --- sandbox mode (DRUZHOK_HOST=systemd) ---------------------------------

  # A unit not confirmed gone blocks every call until a later --stop succeeds,
  # tried again once a minute: two pages never run at once.
  defp unstick(%{stuck: nil} = state), do: {:ok, state}

  defp unstick(%{stuck: id} = state) do
    if System.monotonic_time(:millisecond) < state.down_until do
      {:down, state}
    else
      case stop_unit(state.sandbox, id) do
        :ok ->
          Logger.warning("[fetch] page unit #{id} is gone now; page reading is back")
          {:ok, %{state | stuck: nil, down_until: nil}}

        :error ->
          {:down, stuck(state, id)}
      end
    end
  end

  defp stuck(state, id) do
    wait = state.sandbox.stop_retry_ms

    Logger.error(
      "[fetch] page unit #{id} may still be running; page reading is off for #{wait} ms"
    )

    %{state | stuck: id, down_until: System.monotonic_time(:millisecond) + wait}
  end

  defp sandboxed(request, deadline, from, state) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    case spawn_page(state.sandbox, id) do
      {:ok, port} ->
        # For terminate/2, should this process be stopped mid-page.
        Process.put(:fetch_page, {port, id})
        payload = encode(request)
        # Written from its own process: a port whose reader stalls (a slow
        # unit start, an extractor not reading) suspends the writer, and this
        # one must stay free to enforce the deadline.
        writer =
          spawn(fn ->
            try do
              Port.command(port, [<<byte_size(payload)::32>>, payload])
            rescue
              ArgumentError -> :closed
            end
          end)

        result = read_reply(port, <<>>, deadline)

        # (a) close and kill, (b) drop what the port queued, then answer the
        # caller, then (c) stop the unit before this process takes the next
        # call. The order matters: a port has no flow control toward its
        # owner, so a flooding extractor must be cut off before the wait.
        Process.exit(writer, :kill)
        close_page(port, kill: not match?({_, _, :exited}, result))
        flush(port)
        {reply, state} = outcome(result, id, state)
        GenServer.reply(from, reply)

        stopped = stop_unit(state.sandbox, id)
        Process.delete(:fetch_page)

        case stopped do
          :ok -> {:noreply, state}
          :error -> {:noreply, stuck(state, id)}
        end

      {:error, why} ->
        {:reply, {:error, :worker_down}, log_down(state, "page reader not started: #{why}")}
    end
  end

  defp spawn_page(sandbox, id) do
    {exe, args} = command(sandbox, [id])

    cond do
      not File.exists?(sandbox.helper) ->
        {:error, "#{sandbox.helper} is missing"}

      not File.exists?(exe) ->
        {:error, "#{exe} is missing"}

      true ->
        {:ok,
         Port.open({:spawn_executable, exe}, [
           :binary,
           :stream,
           :exit_status,
           :use_stdio,
           args: args
         ])}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # sudo -n <helper> <args>; tests leave sudo out and run the helper itself.
  defp command(%{sudo: nil, helper: helper}, args), do: {helper, args}
  defp command(%{sudo: sudo, helper: helper}, args), do: {sudo, ["-n", helper | args]}

  # The 4-byte length first: one over @max_reply, or more bytes than it
  # declares, ends the call before any more of it is kept.
  defp read_reply(port, buf, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        buf = buf <> data

        case buf do
          <<len::32, _::binary>> when len > @max_reply ->
            {:failed, "declared #{len} bytes"}

          <<len::32, rest::binary>> when byte_size(rest) > len ->
            {:failed, "sent more than the #{len} bytes it declared"}

          <<len::32, reply::binary>> when byte_size(reply) == len ->
            {:reply, reply}

          _ ->
            read_reply(port, buf, deadline)
        end

      {^port, {:exit_status, status}} when buf == <<>> and status != 0 ->
        {:down, "exited #{status} before a reply", :exited}

      {^port, {:exit_status, status}} ->
        {:failed, "exited #{status} mid-reply", :exited}

      {:EXIT, ^port, reason} ->
        if buf == <<>>,
          do: {:down, inspect(reason), :exited},
          else: {:failed, inspect(reason), :exited}
    after
      remaining -> {:failed, "took longer than its budget"}
    end
  end

  defp outcome({:reply, reply}, _id, state), do: {decode(reply), state}
  defp outcome({tag, why, :exited}, id, state), do: outcome({tag, why}, id, state)

  defp outcome({:failed, why}, id, state) do
    Logger.warning("[fetch] page #{id}: #{why}")
    {{:error, :extract_failed}, state}
  end

  defp outcome({:down, why}, id, state),
    do: {{:error, :worker_down}, log_down(state, "page #{id}: #{why}")}

  # Fail closed, and say so at most once a minute.
  defp log_down(state, message) do
    now = System.monotonic_time(:millisecond)

    if state.down_logged == nil or now - state.down_logged >= @down_log_ms do
      Logger.error("[fetch] #{message}; page reading answers worker_down")
      %{state | down_logged: now}
    else
      state
    end
  end

  # The kill is best effort and only reaches sudo (it keeps druzhok as its real
  # uid); root's systemd-run and the extractor are left to --stop. Skipped once
  # the process has exited: its pid may name another process by now.
  defp close_page(port, kill: kill?) do
    case kill? && Port.info(port, :os_pid) do
      {:os_pid, pid} -> System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)
      _ -> :ok
    end

    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
      {:EXIT, ^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  # Bounded: a hung sudo or systemctl counts as a failed stop.
  defp stop_unit(sandbox, id) do
    {exe, args} = command(sandbox, ["--stop", id])

    case Druzhok.Docs.Runner.cmd(exe, args, @stop_timeout) do
      {_, 0} ->
        :ok

      {out, status} when is_integer(status) ->
        Logger.error("[fetch] --stop #{id} exited #{status}: #{String.slice(out, 0, 300)}")
        :error

      :timeout ->
        Logger.error("[fetch] --stop #{id} took longer than #{@stop_timeout} ms")
        :error

      {:error, e} ->
        Logger.error("[fetch] --stop #{id} could not run: #{Exception.message(e)}")
        :error
    end
  end

  defp encode(%{kind: kind, url: url, body: body, charset: charset}) do
    Jason.encode!(%{kind: kind, url: url, body_b64: Base.encode64(body), charset: charset})
  end

  @impl true
  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("[fetch] worker exited with #{status}; it restarts on the next call")
    {:noreply, %{state | port: nil}}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state), do: {:noreply, %{state | port: nil}}

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{sandbox: sandbox} = state) when sandbox != nil do
    case Process.get(:fetch_page) do
      {port, id} ->
        close_page(port, kill: true)
        stop_unit(sandbox, id)

      nil ->
        :ok
    end

    if state.stuck, do: stop_unit(sandbox, state.stuck)
    :ok
  end

  def terminate(_reason, %{port: port}) when is_port(port) do
    Port.close(port)
  catch
    _, _ -> :ok
  end

  def terminate(_reason, _state), do: :ok

  defp decode(reply) do
    case Jason.decode(reply) do
      # The reply comes from a parser of hostile bytes: only strings are taken.
      {:ok, %{"title" => title, "markdown" => markdown}} when is_binary(markdown) and (is_binary(title) or is_nil(title)) ->
        {:ok, %{title: title || "", markdown: String.slice(markdown, 0, @max_chars)}}

      _ ->
        {:error, :extract_failed}
    end
  end
end
