defmodule Druzhok.Music.ConvertTest do
  @moduledoc "The recording's job dir: input as a file, only a plain out/reference.mp3 read back, always removed."
  use ExUnit.Case, async: false

  alias Druzhok.Music.Convert

  setup do
    root = Path.join(System.tmp_dir!(), "audio-jobs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> Application.delete_env(:druzhok, :audio_convert); File.rm_rf!(root) end)
    %{root: root}
  end

  defp use_script(root, script), do: Application.put_env(:druzhok, :audio_convert, jobs_root: root, script: script)

  defp script(root, body) do
    path = Path.join(Path.dirname(root), "fake-#{System.unique_integer([:positive])}.sh")
    File.write!(path, "#!/usr/bin/env bash\nset -eu\njob=$2\n" <> body)
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)
    path
  end

  test "converts and removes the job dir", %{root: root} do
    use_script(root, Path.expand("../../support/fake_audio_convert.sh", __DIR__))
    assert {:ok, "MP3:hello"} = Convert.run("hello")
    assert {:error, :unreadable} = Convert.run("BAD!")
    assert File.ls!(root) == []
  end

  test "a link in place of the output is never read", %{root: root} do
    use_script(root, script(root, ~s(ln -s /etc/hosts "$job/out/reference.mp3"\necho "$job/out/reference.mp3"\n)))
    assert {:error, :unreadable} = Convert.run("x")
    assert File.ls!(root) == []
  end

  test "an output path other than the expected one is refused", %{root: root} do
    use_script(root, script(root, ~s(echo data > "$job/out/other.mp3"\necho "$job/out/other.mp3"\n)))
    assert {:error, :unreadable} = Convert.run("x")
  end

  test "the input is a plain file in in/", %{root: root} do
    use_script(root, script(root, ~s([ -f "$job/in/input" ] && [ ! -p "$job/in/input" ] || exit 3\ncp "$job/in/input" "$job/out/reference.mp3"\necho "$job/out/reference.mp3"\n)))
    assert {:ok, "abc"} = Convert.run("abc")
  end

  test "at most 2 at a time: a third waits, then gives up as busy", %{root: root} do
    Application.put_env(:druzhok, :audio_convert,
      jobs_root: root, script: script(root, ~s(sleep 1\necho x > "$job/out/reference.mp3"\necho "$job/out/reference.mp3"\n)),
      slot_wait_ms: 200)

    results = for _ <- 1..3, do: Task.async(fn -> Convert.run("x") end)
    results = Enum.map(results, &Task.await(&1, 10_000))
    assert Enum.sort(results) == Enum.sort([{:ok, "x\n"}, {:ok, "x\n"}, {:error, :busy}])

    # Slots come back: the next one runs.
    assert {:ok, "x\n"} = Convert.run("x")
  end

  test "a slot held by a process that died is given back", %{root: root} do
    use_script(root, Path.expand("../../support/fake_audio_convert.sh", __DIR__))
    pids = for _ <- 1..2, do: spawn(fn -> Convert.Slots.run(fn -> Process.sleep(:infinity) end) end)
    Process.sleep(50)
    Enum.each(pids, &Process.exit(&1, :kill))
    Process.sleep(50)
    assert {:ok, "MP3:hi"} = Convert.run("hi")
  end

  test "too little free memory: busy, nothing run", %{root: root} do
    meminfo = Path.join(root, "meminfo")
    File.write!(meminfo, "MemTotal: 8000000 kB\nMemAvailable:  200000 kB\n")
    Application.put_env(:druzhok, :audio_convert, jobs_root: Path.join(root, "jobs"), script: "/nonexistent", meminfo_path: meminfo)
    assert {:error, :busy} = Convert.run("x")
  end

  test "sweep removes what a crash left", %{root: root} do
    use_script(root, "/nonexistent")
    File.mkdir_p!(Path.join([root, "leftover", "in"]))
    assert :ok = Convert.sweep()
    assert File.ls!(root) == []
  end
end
