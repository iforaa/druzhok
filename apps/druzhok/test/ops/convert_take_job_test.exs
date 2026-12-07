defmodule Druzhok.Ops.ConvertTakeJobTest do
  @moduledoc """
  `take_job` of `ops/docs-convert` and `ops/audio-convert` runs as root on a
  job dir druzhok can rename at any moment (the jobs root is root:druzhok
  0771). Swapping the dir for a link between the checks and the chmod must
  never make root chmod or chown the link's target.
  """
  use ExUnit.Case, async: true

  defp run(script, job, chown_body, prelude \\ "") do
    [fun] = Regex.run(~r/^take_job\(\) \{\n.*?^\}\n/ms, File.read!(script))

    bash = """
    set -euo pipefail
    die() { echo "die: $1" >&2; exit 2; }
    # The race: druzhok swaps the dir for a link while root is busy.
    chown() { #{chown_body} command chown "$@"; }
    #{prelude}
    #{fun}
    take_job #{job} "$(id -un):$(id -gn)"
    """

    System.cmd("bash", ["-c", bash], stderr_to_stdout: true)
  end

  for script <- ~w(docs-convert audio-convert) do
    @script Path.expand("../../../../ops/#{script}", __DIR__)

    describe script do
      setup do
        dir = Path.join(System.tmp_dir!(), "take-job-#{System.unique_integer([:positive])}")
        File.mkdir_p!(dir)
        on_exit(fn -> File.rm_rf!(dir) end)
        # A tmp dir on macOS is reached through a link (/var -> /private/var).
        {real, 0} = System.cmd("bash", ["-c", "cd #{dir} && pwd -P"])
        real = String.trim(real)
        job = Path.join(real, "job")
        victim = Path.join(real, "victim")
        File.mkdir_p!(Path.join(job, "in"))
        File.mkdir_p!(victim)
        File.chmod!(job, 0o755)
        File.chmod!(victim, 0o755)
        %{dir: real, job: job, victim: victim}
      end

      test "closes the job dir it entered", %{job: job} do
        assert {_, 0} = run(@script, job, "")
        assert %{mode: mode} = File.stat!(job)
        assert Bitwise.band(mode, 0o777) == 0o700
      end

      test "never chmods the target of a link swapped in after the checks",
           %{dir: dir, job: job, victim: victim} do
        swap = "mv #{job} #{dir}/moved && ln -s #{victim} #{job};"
        assert {_, 0} = run(@script, job, swap)
        assert Bitwise.band(File.stat!(victim).mode, 0o777) == 0o755
        assert Bitwise.band(File.stat!(Path.join(dir, "moved")).mode, 0o777) == 0o700
      end

      test "checks where it really is, not what the name resolves to again",
           %{job: job, victim: victim} do
        # The race bash's cd cannot see: its name walk finds the dir, its chdir
        # lands in the link's target, and its pwd walks the name again.
        prelude = """
        cd() { builtin cd -P -- #{victim}; }
        pwd() { echo #{job}; }
        """

        assert {out, 2} = run(@script, job, "", prelude)
        assert out =~ "job dir moved"
        assert Bitwise.band(File.stat!(victim).mode, 0o777) == 0o755
      end

      test "refuses a job dir that is already a link", %{job: job, victim: victim} do
        File.rm_rf!(job)
        File.ln_s!(victim, job)
        assert {out, 2} = run(@script, job, "")
        assert out =~ "job dir moved"
        assert Bitwise.band(File.stat!(victim).mode, 0o777) == 0o755
      end
    end
  end
end
