defmodule Druzhok.Ops.DruzhokBackupTest do
  @moduledoc """
  Runs `restore_bot` of `ops/druzhok-backup` in bash with `restic` stubbed: it
  copies a fixture snapshot into the restore target. As in a real nightly
  snapshot, the bot's tree holds no databases (nightly leaves them out) and
  the staged copies are the only ones. A bot controls its own tree, so the
  restored one may hold links or odd files where its databases go back; root
  must never write a database through one, and must not lose it either.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../../../ops/druzhok-backup", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "backup-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    # A tmp dir on macOS is reached through a link (/var -> /private/var).
    {real, 0} = System.cmd("bash", ["-c", "cd #{dir} && pwd -P"])
    %{dir: String.trim(real)}
  end

  # The snapshot: the bot's tree under data/tenants/kot and its staged
  # databases under data/backup-stage/tenants/kot.
  defp snapshot(dir, tree) do
    snap = Path.join(dir, "snap")

    for {path, kind} <- tree do
      full = Path.join(snap, path)
      File.mkdir_p!(Path.dirname(full))

      case kind do
        {:file, body} -> File.write!(full, body)
        {:link, target} -> File.ln_s!(target, full)
        :dir -> File.mkdir_p!(full)
        :fifo -> {_, 0} = System.cmd("mkfifo", [full])
      end
    end

    snap
  end

  defp function(text, name) do
    # a one-line function first: the block form would run on to the next `}`
    [fun] = Regex.run(~r/^#{name}\(\) \{[^\n]*\}\n|^#{name}\(\) \{\n.*?^\}\n/ms, text)
    fun
  end

  defp restore(snap, target, tenants \\ "/data/tenants") do
    text = File.read!(@script)
    functions = Enum.map_join(~w(die safe_db_path restore_bot), &function(text, &1))

    script = """
    set -euo pipefail
    TENANTS=#{tenants} STAGE=/data/backup-stage
    load_keys() { :; }
    restic() {
      local t=
      while [ $# -gt 0 ]; do [ "$1" = --target ] && t=$2; shift; done
      cp -R #{snap}/. "$t/"
    }
    #{functions}
    restore_bot kot #{target}
    """

    File.mkdir_p!(target)
    System.cmd("bash", ["-c", script], stderr_to_stdout: true)
  end

  test "puts staged databases back, also into a folder the tree left out", %{dir: dir} do
    snap =
      snapshot(dir, %{
        "data/tenants/kot/x/notes.md" => {:file, "notes"},
        "data/backup-stage/tenants/kot/x/druzhok.db" => {:file, "staged"},
        # cache/ is left out of the tenant tree, its databases are staged
        "data/backup-stage/tenants/kot/cache/a/b.db" => {:file, "cached"}
      })

    out = Path.join(dir, "out")
    assert {_, 0} = restore(snap, out)
    assert File.read!(Path.join(out, "kot/x/druzhok.db")) == "staged"
    assert File.read!(Path.join(out, "kot/cache/a/b.db")) == "cached"
    refute File.exists?(Path.join(out, "kot.left-out"))
  end

  test "never writes through a directory the bot swapped for a link", %{dir: dir} do
    victim = Path.join(dir, "victim")
    File.mkdir_p!(victim)
    File.write!(Path.join(victim, "druzhok.db"), "everyone's data")

    snap =
      snapshot(dir, %{
        "data/tenants/kot/x" => {:link, victim},
        "data/tenants/kot/y/notes.md" => {:file, "notes"},
        "data/backup-stage/tenants/kot/x/druzhok.db" => {:file, "bot's file"},
        "data/backup-stage/tenants/kot/y/state.db" => {:file, "staged"}
      })

    out = Path.join(dir, "out")
    assert {text, 1} = restore(snap, out)
    assert text =~ "x/druzhok.db could not go back"
    assert File.read!(Path.join(victim, "druzhok.db")) == "everyone's data"
    # Not lost: kept aside for the operator.
    assert File.read!(Path.join(out, "kot.left-out/x/druzhok.db")) == "bot's file"
    # The other database still goes back.
    assert File.read!(Path.join(out, "kot/y/state.db")) == "staged"
  end

  test "never writes through a database that is itself a link", %{dir: dir} do
    victim = Path.join(dir, "victim.db")
    File.write!(victim, "everyone's data")

    snap =
      snapshot(dir, %{
        "data/tenants/kot/x/druzhok.db" => {:link, victim},
        "data/backup-stage/tenants/kot/x/druzhok.db" => {:file, "bot's file"}
      })

    out = Path.join(dir, "out")
    assert {text, 1} = restore(snap, out)
    assert text =~ "x/druzhok.db could not go back"
    assert File.read!(victim) == "everyone's data"
    assert File.read!(Path.join(out, "kot.left-out/x/druzhok.db")) == "bot's file"
  end

  test "does not block on a FIFO the bot left where its database goes", %{dir: dir} do
    snap =
      snapshot(dir, %{
        "data/tenants/kot/x/druzhok.db" => :fifo,
        "data/backup-stage/tenants/kot/x/druzhok.db" => {:file, "staged"}
      })

    out = Path.join(dir, "out")
    task = Task.async(fn -> restore(snap, out) end)
    assert {text, 1} = Task.await(task, 10_000)
    assert text =~ "x/druzhok.db could not go back"
    assert File.read!(Path.join(out, "kot.left-out/x/druzhok.db")) == "staged"
  end

  test "refuses a target inside the tenants dir", %{dir: dir} do
    snap = snapshot(dir, %{"data/tenants/kot/a" => :dir})
    tenants = Path.join(dir, "tenants")
    assert {text, 1} = restore(snap, Path.join(tenants, "restore"), tenants)
    assert text =~ "restore outside"
  end

  test "safe_db_path refuses dot parts and a directory as the last part", %{dir: dir} do
    fun = function(File.read!(@script), "safe_db_path")
    File.mkdir_p!(Path.join(dir, "a/b"))

    ok? = fn rel ->
      {_, code} = System.cmd("bash", ["-c", "#{fun}safe_db_path #{dir} '#{rel}'"])
      code == 0
    end

    assert ok?.("a/b/new.db")
    assert ok?.("a/new/dir/x.db")
    refute ok?.("a/../a/b/x.db")
    refute ok?.("./a/x.db")
    refute ok?.("a//x.db")
    refute ok?.("a/b")
  end
end
