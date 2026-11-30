defmodule Druzhok.Ops.BuildRootTest do
  @moduledoc """
  `ops/build-root` needs root and debootstrap, so it runs here with every path
  below a temp dir and debootstrap, chroot, mount and sqlite3 stubbed: the
  fix-ups, the self-check and --prune's choices are what is tested, not apt.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../../../ops/build-root", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "build-root-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "opt"))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # `debootstrap` makes a tree shaped like minbase's (with system users in
  # passwd and a few device files), `chroot` logs and answers fc-list.
  defp build_root(dir, args, opts \\ []) do
    calls = Path.join(dir, "calls")
    extra = Keyword.get(opts, :debootstrap_extra, "")

    stubs = """
    id() { echo 0; }
    rm() { local a=(); for x in "$@"; do [ "$x" = --one-file-system ] || a+=("$x"); done; command rm "${a[@]}"; }
    chown() { :; }
    mount() { echo "mount $*" >> #{calls}; }
    umount() { echo "umount $*" >> #{calls}; }
    mountpoint() { return 1; }
    install() { mkdir -p "${@: -1}"; }
    # GNU stat's %d:%i, from the path's name: /proc/<pid>/root/ is "live" when the
    # file proc/<pid> under the test dir names an image.
    stat() {
      local p=${@: -1}
      case "$p" in
        /proc/*/root/) cat "#{dir}/proc/$(echo "$p" | cut -d/ -f3)" 2>/dev/null || return 1 ;;
        *) echo "1:$(basename "$p")" ;;
      esac
    }
    debootstrap() {
      echo "debootstrap $*" >> #{calls}
      local t=$4
      mkdir -p "$t"/etc/apt/sources.list.d "$t"/usr/sbin "$t"/usr/bin "$t"/bin "$t"/dev "$t"/proc "$t"/sys \\
        "$t"/run "$t"/var/lib/apt/lists "$t"/var/log "$t"/tmp "$t"/usr/local/sbin "$t"/usr/local/bin \\
        "$t"/usr/local/lib "$t"/usr/share/doc/bash "$t"/root
      printf 'root:x:0:0::/root:/bin/bash\\n_apt:x:42:65534::/nonexistent:/usr/sbin/nologin\\n' > "$t"/etc/passwd
      printf 'root:x:0:\\n' > "$t"/etc/group
      echo 'root:*:1::::::' > "$t"/etc/shadow
      : > "$t"/dev/null
      : > "$t"/usr/bin/tini
      echo copyright > "$t"/usr/share/doc/bash/copyright
      echo x > "$t"/var/lib/apt/lists/x
      echo 127.0.0.53 > "$t"/etc/resolv.conf
      #{extra}
    }
    chroot() {
      shift
      echo "chroot $*" >> #{calls}
      case "$*" in *fc-list*) echo "/usr/share/fonts/x.ttf: X" ;; esac
    }
    sqlite3() { cat #{dir}/names 2>/dev/null || true; }
    """

    script =
      File.read!(Keyword.get(opts, :script, @script))
      |> String.replace(~S<[ "$(id -u)" -eq 0 ] || die "must run as root">, "")
      |> String.replace("OPT=/data/opt", "OPT=#{dir}/opt")
      |> String.replace("BUILD_ROOT_DIR=/data/.bot-root-build", "BUILD_ROOT_DIR=#{dir}/build")
      |> String.replace("DRUZHOK_ENV=/etc/druzhok/druzhok.env", "DRUZHOK_ENV=#{dir}/druzhok.env")
      |> String.replace("MOUNTINFO=/proc/self/mountinfo", "MOUNTINFO=#{dir}/mountinfo")

    File.write!(Path.join(dir, "druzhok.env"), "DATABASE_PATH=#{dir}/db\n")
    File.write!(Path.join(dir, "db"), "")

    {out, code} =
      System.cmd("bash", ["-c", stubs <> script, "build-root" | args],
        stderr_to_stdout: true,
        env: [{"BUILD_ROOT_MIRROR", "http://mirror.test/ubuntu"}]
      )

    log = if File.exists?(calls), do: File.read!(calls), else: ""
    {out, code, log}
  end

  defp today, do: Calendar.strftime(DateTime.utc_now(), "%Y%m%d")

  test "builds a dated image with the fix-ups root.conf needs", %{dir: dir} do
    assert {out, 0, log} = build_root(dir, [])
    image = Path.join(dir, "opt/root-#{today()}")
    assert out =~ "built #{image}"
    assert log =~ "debootstrap --variant=minbase --components=main,universe noble"
    assert log =~ "apt-get -y --no-install-recommends install bash coreutils"
    refute log =~ "python3"
    assert log =~ "fc-cache -f"

    assert File.read_link!(Path.join(image, "etc/resolv.conf")) == "/run/systemd/resolve/stub-resolv.conf"
    assert File.read_link!(Path.join(image, "opt/hermes")) == "/data/opt/hermes"
    assert File.read!(Path.join(image, "etc/hostname")) == "bot\n"
    assert File.read!(Path.join(image, "etc/passwd")) == ""
    assert File.read!(Path.join(image, "etc/group")) == ""
    refute File.exists?(Path.join(image, "etc/shadow"))
    assert File.ls!(Path.join(image, "dev")) == []
    assert File.ls!(Path.join(image, "data")) == []
    assert File.ls!(Path.join(image, "usr/share/doc")) == []
    assert File.ls!(Path.join(image, "var/lib/apt/lists")) == []
    refute File.exists?(Path.join(image, "usr/sbin/policy-rc.d"))

    for p <- ~w(usr/local/bin/soffice usr/local/bin/libreoffice usr/local/lib/bot-tools),
        do: assert(File.exists?(Path.join(image, p)), p)

    # The sources include the security pocket.
    assert File.read!(Path.join(image, "etc/apt/sources.list")) =~ "noble-security"
    # Built outside /data/opt (bots have it bound), and nothing left there.
    assert log =~ "debootstrap --variant=minbase --components=main,universe noble #{dir}/build/root-#{today()}"
    assert File.ls!(Path.join(dir, "opt")) == ["root-#{today()}"]
    assert File.ls!(Path.join(dir, "build")) == []
  end

  test "an existing image is never rebuilt", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "opt/root-#{today()}"))
    assert {out, 1, log} = build_root(dir, [])
    assert out =~ "never rebuilt in place"
    assert log == ""
  end

  test "an image without tini fails the build: a gvisor bot's PID 1", %{dir: dir} do
    assert {out, 1, _} = build_root(dir, [], debootstrap_extra: ~s(rm -f "$t"/usr/bin/tini))
    assert out =~ "/usr/bin/tini is not a plain file"
    assert File.read!(@script) =~ ~r/^PACKAGES=\(.* tini/m
  end

  test "a forbidden tool or the word druzhok fails the build and leaves nothing", %{dir: dir} do
    for extra <- [~s(: > "$t"/usr/bin/python3), ~s(echo druzhok-a2 > "$t"/etc/mailname)] do
      assert {out, 1, _} = build_root(dir, [], debootstrap_extra: extra)
      assert out =~ "python3 is in the image" or out =~ "names druzhok", out
      assert File.ls!(Path.join(dir, "opt")) == []
      assert File.ls!(Path.join(dir, "build")) == []
    end
  end

  describe "--prune" do
    defp images(dir, dates),
      do: for(d <- dates, do: File.mkdir_p!(Path.join(dir, "opt/root-#{d}")))

    test "removes only images no row names, keeping the newest", %{dir: dir} do
      images(dir, ~w(20261101 20261115 20261120 20261201))
      File.write!(Path.join(dir, "names"), "20261115\n")
      File.mkdir_p!(Path.join(dir, "opt/hermes-0.23.1-6"))

      assert {out, 0, _} = build_root(dir, ["--prune"])
      assert out =~ "removed root-20261101"
      assert out =~ "removed root-20261120"

      assert Enum.sort(File.ls!(Path.join(dir, "opt"))) ==
               ~w(hermes-0.23.1-6 root-20261115 root-20261201)
    end

    # A unit's root is its mount namespace's root: readlink says "/", so it is
    # matched by device and inode, which the stat stub fakes by name.
    test "keeps an image a process runs on, which no row names", %{dir: dir} do
      images(dir, ~w(20261101 20261115 20261201))
      File.mkdir_p!(Path.join(dir, "proc"))
      File.write!(Path.join(dir, "proc/1"), "1:root-20261101\n")

      script =
        File.read!(@script)
        |> String.replace("for r in /proc/[0-9]*/root; do", "for r in /proc/1/root; do")

      File.write!(Path.join(dir, "patched"), script)
      assert {out, 0, _} = build_root(dir, ["--prune"], script: Path.join(dir, "patched"))
      assert out =~ "keep root-20261101 (a process runs on it)"
      assert out =~ "removed root-20261115"
    end

    # A gvisor bot's sandbox runs on an overlay with the image as its lower layer.
    test "keeps an image a sandbox's overlay is on, which no row names", %{dir: dir} do
      images(dir, ~w(20261101 20261110 20261115 20261201))

      File.write!(
        Path.join(dir, "mountinfo"),
        "412 30 0:91 / /run/bot-sandbox/kot/rootfs rw,relatime - overlay overlay " <>
          "rw,lowerdir=#{dir}/opt/root-20261101,upperdir=/run/bot-sandbox/kot/ovl/upper,workdir=/run/bot-sandbox/kot/ovl/work\n"
      )

      assert {out, 0, _} = build_root(dir, ["--prune"])
      assert out =~ "keep root-20261101 (a sandbox's overlay is on it)"
      assert out =~ "removed root-20261110"
      assert out =~ "removed root-20261115"
    end

    test "without a readable database nothing is pruned", %{dir: dir} do
      images(dir, ~w(20261101 20261201))
      File.write!(Path.join(dir, "druzhok.env"), "DATABASE_PATH=#{dir}/missing\n")

      script =
        File.read!(@script)
        |> String.replace(~S<[ "$(id -u)" -eq 0 ] || die "must run as root">, "")
        |> String.replace("OPT=/data/opt", "OPT=#{dir}/opt")
      |> String.replace("BUILD_ROOT_DIR=/data/.bot-root-build", "BUILD_ROOT_DIR=#{dir}/build")
        |> String.replace("DRUZHOK_ENV=/etc/druzhok/druzhok.env", "DRUZHOK_ENV=#{dir}/druzhok.env")

      {out, 1} = System.cmd("bash", ["-c", script, "build-root", "--prune"], stderr_to_stdout: true)
      assert out =~ "nothing pruned"
      assert length(File.ls!(Path.join(dir, "opt"))) == 2
    end
  end
end
