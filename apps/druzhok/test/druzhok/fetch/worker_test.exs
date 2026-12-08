defmodule Druzhok.Fetch.WorkerTest do
  # async: false — one named worker process.
  use ExUnit.Case, async: false

  @moduletag :fetch_worker

  alias Druzhok.Fetch.Worker

  @fixtures Path.expand("../../fixtures/fetch", __DIR__)

  test "an article page comes back as markdown with its title and without the chrome" do
    html = File.read!(Path.join(@fixtures, "article.html"))
    assert {:ok, %{title: title, markdown: md}} = Worker.extract(:html, "https://koleso.example/bike", html)

    assert title =~ "Как выбрать велосипед"
    assert md =~ "# Как выбрать велосипед"
    assert md =~ "Рама и посадка"
    assert md =~ "планетарная втулка"
    assert md =~ "обзоре планетарных втулок"
    assert md =~ "Дисковые"
    refute md =~ "cookies"
    refute md =~ "Реклама"
    refute md =~ "Политика конфиденциальности"
    refute md =~ "dataLayer"
  end

  test "a windows-1251 page with a meta charset is read as text, not mojibake" do
    html = File.read!(Path.join(@fixtures, "article-cp1251.html"))
    assert {:ok, %{title: title, markdown: md}} = Worker.extract(:html, "https://koleso.example/hub", html)
    assert title =~ "Ремонт втулки"
    assert md =~ "сателлиты начинают подклинивать"
    refute md =~ "\uFFFD"
  end

  test "the Content-Type charset decodes a page that declares none itself" do
    html = File.read!(Path.join(@fixtures, "article-cp1251-nometa.html"))

    assert {:ok, %{markdown: md}} =
             Worker.extract(:html, "https://koleso.example/hub", html, charset: "windows-1251")

    assert md =~ "тормозной барабан"
    refute md =~ "\uFFFD"
  end

  test "a PDF comes back page by page with its title" do
    pdf = File.read!(Path.join(@fixtures, "report.pdf"))
    assert {:ok, %{title: "Quarterly Report Q3", markdown: md}} = Worker.extract(:pdf, "https://x.example/report.pdf", pdf)
    assert md =~ "Revenue grew twelve percent"
    assert md =~ "---"
    assert md =~ "Second page"
  end

  test "an RSS feed becomes a dated headline list with plain-text summaries" do
    rss = File.read!(Path.join(@fixtures, "feed.rss"))
    assert {:ok, %{title: title, markdown: md}} = Worker.extract(:feed, "https://koleso.example/rss", rss)

    assert title == "Колесо — новости велоспорта"
    assert md =~ "# Колесо — новости велоспорта"
    assert md =~ "[Десять ошибок при покупке первого велосипеда](https://koleso.example/articles/1)"
    assert md =~ "2026-09-05"
    assert md =~ "размер рамы, тип тормозов"
    refute md =~ "<b>"
    refute md =~ "<img"
    assert md =~ "[Зимняя резина для велосипеда: шипы или нет](https://koleso.example/articles/3)"
  end

  test "an Atom feed is read the same way" do
    atom = File.read!(Path.join(@fixtures, "feed.atom"))
    assert {:ok, %{title: "Koleso Engineering Blog", markdown: md}} = Worker.extract(:feed, "https://blog.koleso.example/atom", atom)

    assert md =~ "[Measuring spoke tension with a phone](https://blog.koleso.example/spoke-tension)"
    assert md =~ "[Why hub gears fail in the cold](https://blog.koleso.example/hub-cold)"
    assert md =~ "Old grease thickens"
    refute md =~ "<p>"
  end

  test "plain text is passed through" do
    assert {:ok, %{markdown: "hello\nworld"}} = Worker.extract(:text, "https://x.example/a.txt", "hello\nworld")
  end

  test "junk is an extraction failure, not a crash, and the worker keeps serving" do
    assert {:error, :extract_failed} = Worker.extract(:pdf, "https://x.example/bad.pdf", "not a pdf at all")
    assert {:ok, %{markdown: "still here"}} = Worker.extract(:text, "u", "still here")
  end

  test "a worker killed mid-flight fails that call and is back for the next" do
    port_owner = Process.whereis(Worker)
    assert is_pid(port_owner)
    %{port: port} = :sys.get_state(Worker)
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    System.cmd("kill", ["-9", to_string(os_pid)])
    Process.sleep(200)
    assert {:ok, %{markdown: "again"}} = Worker.extract(:text, "u", "again")
  end

  test "a worker that overruns its budget is killed, not just cut off" do
    hang = Path.join(@fixtures, "hang.sh")
    {:ok, _} = Worker.start_link(bin: hang, name: :hang_worker)
    %{port: port} = :sys.get_state(:hang_worker)
    {:os_pid, os_pid} = Port.info(port, :os_pid)

    assert {:error, :extract_failed} = Worker.extract(:text, "u", "x", server: :hang_worker, timeout: 200)
    Process.sleep(100)
    {_, status} = System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true)
    assert status != 0, "worker os process #{os_pid} still alive after the timeout"
  end

  test "a request that spent its whole budget in the queue is dropped, not run" do
    hang = Path.join(@fixtures, "hang.sh")
    {:ok, _} = Worker.start_link(bin: hang, name: :queue_worker)
    started = System.monotonic_time(:millisecond)

    results =
      1..2
      |> Enum.map(fn _ -> Task.async(fn -> Worker.extract(:text, "u", "x", server: :queue_worker, timeout: 300) end) end)
      |> Task.await_many(5_000)

    assert Enum.all?(results, &match?({:error, _}, &1))
    # The second call would have cost another 300 ms had it been run.
    assert System.monotonic_time(:millisecond) - started < 550
  end
end

defmodule Druzhok.Fetch.WorkerListingTest do
  use ExUnit.Case, async: false
  @moduletag :fetch_worker

  alias Druzhok.Fetch.Worker

  @fixtures Path.expand("../../fixtures/fetch", __DIR__)

  # Article extractors drop card headlines on a listing page; the worker adds
  # them back as a linked list so "what are the top stories" can be answered.
  test "a listing page keeps its headlines as links" do
    html = File.read!(Path.join(@fixtures, "listing.html"))
    assert {:ok, %{markdown: md}} = Worker.extract(:html, "https://koleso.example/articles/", html)

    assert md =~ "[Десять ошибок при покупке первого велосипеда](https://koleso.example/articles/1)"
    assert md =~ "[Планетарная втулка против кассеты](https://koleso.example/articles/2)"
    assert md =~ "[Обзор фонарей до трёх тысяч рублей](https://koleso.example/articles/5)"
    refute md =~ "Войти"
  end

  test "an article page gets no headline appendix" do
    html = File.read!(Path.join(@fixtures, "article.html"))
    assert {:ok, %{markdown: md}} = Worker.extract(:html, "https://koleso.example/bike", html)
    refute md =~ "Заголовки на странице"
  end
end

defmodule Druzhok.Fetch.WorkerSandboxTest do
  # Sandbox mode (DRUZHOK_HOST=systemd) against a fake ops/fetch-extract: one
  # helper run per page, and every call ends with `--stop <id>` before the
  # next page starts. No sudo and no systemd here.
  use ExUnit.Case, async: true

  alias Druzhok.Fetch.Worker

  @fake Path.expand("../../fixtures/fetch/fake-fetch-extract.py", __DIR__)
  @id ~r/\A[A-Za-z0-9_-]{16,64}\z/

  setup do
    dir = Path.join(System.tmp_dir!(), "fetch-sandbox-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    helper = Path.join(dir, "fetch-extract")
    File.cp!(@fake, helper)
    File.chmod!(helper, 0o755)

    # fetch_worker_bin must only switch reading on: running it is a failure.
    bin = Path.join(dir, "python")
    File.write!(bin, "#!/bin/sh\ntouch #{dir}/bin-ran\nexec sleep 30\n")
    File.chmod!(bin, 0o755)

    %{dir: dir, helper: helper, bin: bin}
  end

  defp start(ctx, extra \\ []) do
    sandbox = Keyword.merge([sudo: nil, helper: ctx.helper], extra)
    name = :"sandbox_#{System.unique_integer([:positive])}"
    start_supervised!({Worker, name: name, bin: ctx.bin, sandbox: sandbox}, id: name)
    name
  end

  defp mode(ctx, mode), do: File.write!(Path.join(ctx.dir, "mode"), mode)

  # Waits for the worker to finish the call it is on (its --stop included).
  defp calls(ctx, server) do
    :sys.get_state(server)

    case File.read(Path.join(ctx.dir, "calls")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&String.split(&1, " "))
      _ -> []
    end
  end

  defp extract(server, opts \\ []),
    do: Worker.extract(:text, "u", "x", Keyword.put_new(opts, :server, server))

  # The first call (in the given mode), then a good one: each page was its own
  # helper run, stopped before the next started.
  defp assert_stopped_before_next(ctx, server, first_result, opts \\ []) do
    assert first_result == extract(server, opts)
    mode(ctx, "good")
    assert {:ok, %{markdown: "page u"}} = extract(server)

    assert [["start", a], ["stop", a], ["start", b], ["stop", b]] = calls(ctx, server)
    assert a != b
    assert a =~ @id and b =~ @id
    refute File.exists?(Path.join(ctx.dir, "bin-ran"))
    a
  end

  test "a good reply comes back and the page's unit is stopped", ctx do
    server = start(ctx)
    assert_stopped_before_next(ctx, server, {:ok, %{title: "t", markdown: "page u"}})
  end

  test "a reply that is not JSON fails the page and the unit is stopped", ctx do
    server = start(ctx)
    mode(ctx, "bad_json")
    assert_stopped_before_next(ctx, server, {:error, :extract_failed})
  end

  test "a reply whose title is not a string fails the page, not the worker", ctx do
    server = start(ctx)
    mode(ctx, "bad_title")
    assert_stopped_before_next(ctx, server, {:error, :extract_failed})
  end

  test "an extractor that dies before answering is worker_down, then stopped", ctx do
    server = start(ctx)
    mode(ctx, "crash")
    assert_stopped_before_next(ctx, server, {:error, :worker_down})
  end

  test "an extractor that dies mid-reply fails the page, then is stopped", ctx do
    server = start(ctx)
    mode(ctx, "crash_mid_reply")
    assert_stopped_before_next(ctx, server, {:error, :extract_failed})
  end

  test "an extractor over its budget is killed and stopped", ctx do
    server = start(ctx)
    mode(ctx, "hang")
    page = assert_stopped_before_next(ctx, server, {:error, :extract_failed}, timeout: 1_000)
    pid = File.read!(Path.join(ctx.dir, "pid." <> page))
    {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0, "the helper #{pid} is still alive after the timeout"
  end

  test "an extractor that never reads a large request still meets the deadline", ctx do
    server = start(ctx)
    mode(ctx, "no_read")
    started = System.monotonic_time(:millisecond)
    body = :binary.copy("z", 2 * 1024 * 1024)

    assert {:error, :extract_failed} =
             Worker.extract(:text, "u", body, server: server, timeout: 1_000)

    assert System.monotonic_time(:millisecond) - started < 3_000
    mode(ctx, "good")
    assert {:ok, _} = extract(server)
    assert [["start", a], ["stop", a], ["start", b], ["stop", b]] = calls(ctx, server)
    assert a != b
  end

  test "a declared length over 4 MiB ends the call before it is read", ctx do
    server = start(ctx)
    mode(ctx, "huge")
    # Cut at once, not at the deadline (the fake then sleeps 30 s).
    started = System.monotonic_time(:millisecond)
    assert_stopped_before_next(ctx, server, {:error, :extract_failed}, timeout: 10_000)
    assert System.monotonic_time(:millisecond) - started < 5_000
  end

  test "more bytes than the frame declared end the call", ctx do
    server = start(ctx)
    mode(ctx, "extra")
    # Cut at once, not at the deadline (the fake then sleeps 30 s).
    started = System.monotonic_time(:millisecond)
    assert_stopped_before_next(ctx, server, {:error, :extract_failed}, timeout: 10_000)
    assert System.monotonic_time(:millisecond) - started < 5_000
  end

  test "a flooding extractor is cut off and nothing of it stays queued", ctx do
    server = start(ctx)
    mode(ctx, "flood")
    assert {:error, :extract_failed} = extract(server)
    # The answer comes before --stop, which keeps the worker busy a while: what
    # the port had queued must already be gone, not left for handle_info.
    # (The port's own EXIT may still come in after the close; it carries no data.)
    {:messages, queued} = Process.info(Process.whereis(server), :messages)
    assert Enum.filter(queued, &match?({port, {:data, _}} when is_port(port), &1)) == []
    assert [["start", a], ["stop", a]] = calls(ctx, server)
  end

  test "a missing helper is worker_down and the unsandboxed worker never runs", ctx do
    server = start(ctx, helper: Path.join(ctx.dir, "no-such-helper"))
    assert {:error, :worker_down} = extract(server)
    assert {:error, :worker_down} = extract(server)
    refute File.exists?(Path.join(ctx.dir, "bin-ran"))
  end

  test "a helper that refuses is worker_down and the unsandboxed worker never runs", ctx do
    server = start(ctx)
    mode(ctx, "refuse")
    assert {:error, :worker_down} = extract(server)
    assert [["start", a], ["stop", a]] = calls(ctx, server)
    refute File.exists?(Path.join(ctx.dir, "bin-ran"))
  end

  test "a stop that fails keeps every page off until a later stop succeeds", ctx do
    server = start(ctx, stop_retry_ms: 300)
    File.write!(Path.join(ctx.dir, "stop"), "fail")
    assert {:ok, _} = extract(server)
    # Refused at once: nothing started while the last unit may still run.
    assert {:error, :worker_down} = extract(server)
    assert [["start", a], ["stop", a]] = calls(ctx, server)

    File.write!(Path.join(ctx.dir, "stop"), "ok")
    Process.sleep(350)
    assert {:ok, _} = extract(server)

    assert [["start", ^a], ["stop", ^a], ["stop", ^a], ["start", b], ["stop", b]] =
             calls(ctx, server)

    assert a != b
  end

  test "page reading off (no fetch_worker_bin) never starts the helper", ctx do
    name = :"sandbox_off_#{System.unique_integer([:positive])}"

    start_supervised!({Worker, name: name, bin: nil, sandbox: [sudo: nil, helper: ctx.helper]},
      id: name
    )

    assert {:error, :worker_down} = extract(name)
    assert calls(ctx, name) == []
  end
end
