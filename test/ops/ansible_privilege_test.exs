defmodule Baudrate.Ops.AnsiblePrivilegeTest do
  @moduledoc """
  A root task must not trust a path the service user, or another user of the
  host, can swap: found by the security audit of 2026-12-25.
  """
  use ExUnit.Case, async: true

  @roles Path.expand("../../ansible/roles", __DIR__)

  defp tasks(role) do
    path = Path.join([@roles, role, "tasks/main.yml"])
    path |> File.read!() |> String.split(~r/^- name: /m) |> tl()
  end

  test "root owns the directory the backup directories are in, and follows no symlink" do
    files = Enum.filter(tasks("backup"), &(&1 =~ "state: directory" and &1 =~ "backup_path"))
    assert [root, children] = files
    assert root =~ ~s(path: "{{ backup_path }}")
    assert root =~ "owner: root"
    refute children =~ ~s(- "{{ backup_path }}"\n)
    for task <- files, do: assert(task =~ "follow: false")
  end

  test "nothing is downloaded to or unpacked from a shared temporary directory" do
    for path <- Path.wildcard(@roles <> "/*/tasks/*.yml") do
      refute File.read!(path) =~ ~r/^\s+(dest|src|path): "?\/(var\/)?tmp/m, path
    end
  end

  # systemd reads EnvironmentFile= as root, through a link the service user may
  # have put in the file's place.
  test "no unit makes root read a file the service user owns" do
    units = Path.wildcard(@roles <> "/*/templates/*.service.j2")
    assert length(units) >= 2

    for path <- units do
      unit = File.read!(path)
      refute unit =~ ~r/^EnvironmentFile=/m, path
      assert unit =~ "ExecStart=/usr/local/libexec/baudrate-with-env ", path
    end
  end

  # Debian has no /usr/local/libexec, and copy does not create it: the first
  # v2.7.0 deploy stopped there.
  test "each role that installs the environment script creates its directory first" do
    for role <- ["backup", "deploy"] do
      names = role |> tasks() |> Enum.map(&hd(String.split(&1, "\n")))
      dir = Enum.find_index(names, &(&1 == "Create the directory for the environment script"))

      copy =
        Enum.find_index(names, &(&1 =~ "Install the script that loads the environment file"))

      assert is_integer(dir) and dir + 1 == copy, role
    end
  end

  test "the environment script passes values through untouched, and the command's exit status" do
    script = Path.join(@roles, "deploy/files/baudrate-with-env")
    file = Path.join(System.tmp_dir!(), "with-env-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(file) end)
    File.write!(file, "# comment=no\n\nA=p&w$HOME `id` \"q\" = x\nB=last, no newline")

    assert {out, 7} =
             System.cmd("bash", [
               script,
               file,
               "sh",
               "-c",
               ~S(printf '%s|%s|%s' "$A" "$B" "$1"; exit 7),
               "_",
               "a b"
             ])

    assert out == ~S(p&w$HOME `id` "q" = x|last, no newline|a b)
  end

  test "the app's database role can create nothing outside its own database" do
    role = File.read!(Path.join(@roles, "postgresql/tasks/main.yml"))
    assert role =~ "role_attr_flags: NOCREATEDB"
    assert role =~ ~r/roles: PUBLIC\n\s+privs: CONNECT,TEMPORARY\n\s+state: absent/
  end

  test "the service user's own toolchain and build are deleted as that user" do
    for role <- ["elixir", "debian_upgrade"], task <- tasks(role) do
      if task =~ "state: absent" and
           task =~ ~r/item\.path|kerl-home|_build/ and task =~ "ansible.builtin.file" do
        assert task =~ ~s(become_user: "{{ baudrate_user }}"), hd(String.split(task, "\n"))
      end
    end
  end
end
