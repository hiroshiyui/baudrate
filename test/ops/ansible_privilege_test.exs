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

  test "the service user's own toolchain and build are deleted as that user" do
    for role <- ["elixir", "debian_upgrade"], task <- tasks(role) do
      if task =~ "state: absent" and
           task =~ ~r/item\.path|kerl-home|_build/ and task =~ "ansible.builtin.file" do
        assert task =~ ~s(become_user: "{{ baudrate_user }}"), hd(String.split(task, "\n"))
      end
    end
  end
end
