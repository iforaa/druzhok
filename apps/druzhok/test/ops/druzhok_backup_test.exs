defmodule Druzhok.Ops.DruzhokBackupTest do
  @moduledoc """
  Runs `restore_bot` of `ops/druzhok-backup` in bash with `restic` stubbed: it
  copies a fixture snapshot into the restore target. A bot controls its own
  tree, so the restored one may hold links where its databases go back; root
  must never write a database through one.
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
      end
    end

    snap
  end

  defp restore(_dir, snap, target, tenants \\ "/data/tenants") do
    text = File.read!(@script)

    functions =
      for f <- ~w(die no_link_path restore_bot), into: "" do
        # a one-line function first: the block form would run on to the next `}`
        [fun] = Regex.run(~r/^#{f}\(\) \{[^\n]*\}\n|^#{f}\(\) \{\n.*?^\}\n/ms, text)
        fun
      end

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

  test "puts a staged database back in place", %{dir: dir} do
    snap =
      snapshot(dir, %{
        "data/tenants/kot/x/druzhok.db" => {:file, "old"},
        "data/backup-stage/tenants/kot/x/druzhok.db" => {:file, "staged"}
      })

    out = Path.join(dir, "out")
    assert {_, 0} = restore(dir, snap, out)
    assert File.read!(Path.join(out, "kot/x/druzhok.db")) == "staged"
  end

  test "never writes through a directory the bot swapped for a link", %{dir: dir} do
    victim = Path.join(dir, "victim")
    File.mkdir_p!(victim)
    File.write!(Path.join(victim, "druzhok.db"), "everyone's data")

    snap =
      snapshot(dir, %{
        "data/tenants/kot/x" => {:link, victim},
        "data/tenants/kot/y/state.db" => {:file, "old"},
        "data/backup-stage/tenants/kot/x/druzhok.db" => {:file, "bot's file"},
        "data/backup-stage/tenants/kot/y/state.db" => {:file, "staged"}
      })

    out = Path.join(dir, "out")
    assert {text, 1} = restore(dir, snap, out)
    assert text =~ "left out x/druzhok.db"
    assert File.read!(Path.join(victim, "druzhok.db")) == "everyone's data"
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

    assert {text, 1} = restore(dir, snap, Path.join(dir, "out"))
    assert text =~ "left out x/druzhok.db"
    assert File.read!(victim) == "everyone's data"
  end

  test "refuses a target inside the tenants dir", %{dir: dir} do
    snap = snapshot(dir, %{"data/tenants/kot/a" => :dir})
    tenants = Path.join(dir, "tenants")
    assert {text, 1} = restore(dir, snap, Path.join(tenants, "restore"), tenants)
    assert text =~ "restore outside"
  end

  test "no_link_path refuses dot parts and a directory as the last part", %{dir: dir} do
    [fun] = Regex.run(~r/^no_link_path\(\) \{.*?^\}\n/ms, File.read!(@script))
    File.mkdir_p!(Path.join(dir, "a/b"))

    ok? = fn rel ->
      {_, code} = System.cmd("bash", ["-c", "#{fun}no_link_path #{dir} '#{rel}'"])
      code == 0
    end

    assert ok?.("a/b/new.db")
    refute ok?.("a/../a/b/x.db")
    refute ok?.("./a/x.db")
    refute ok?.("a//x.db")
    refute ok?.("a/b")
  end
end
