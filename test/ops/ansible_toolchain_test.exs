defmodule Ops.AnsibleToolchainTest do
  @moduledoc """
  The server compiles what production runs (ADR 0037), so Ansible may install
  only the Erlang, Elixir and Rust the repository pins, and nothing "current"
  ([ADR 0096](../../doc/adr/0096-the-server-runs-only-pinned-toolchains.md)).
  """
  use ExUnit.Case, async: true

  @ansible Path.expand("../../ansible", __DIR__)
  @dockerfile Path.expand("../../ci/image/Dockerfile", __DIR__)

  defp read(path), do: @ansible |> Path.join(path) |> File.read!()

  defp task_files do
    for dir <- ["roles/*/tasks", "roles/*/handlers", "playbooks"],
        path <- Path.wildcard(Path.join([@ansible, dir, "*.yml"])),
        do: path
  end

  # Comments explain what is avoided, by name.
  defp code(path) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&(&1 =~ ~r/^\s*#/))
    |> Enum.join("\n")
  end

  test "the inventory reads the repository's pins and holds none of its own" do
    vars = read("inventory/group_vars/all.yml")

    for {name, source} <- [
          {"erlang_version", "tool_versions_file"},
          {"elixir_version", "tool_versions_file"},
          {"rust_version", "rust_toolchain_file"}
        ] do
      assert [[_, value]] = Regex.scan(~r/^#{name}: (.+)$/m, vars)
      assert value =~ source, "#{name} must be read from the pin file, got: #{value}"
    end
  end

  test "only the toolchain role installs Erlang, Elixir or Rust" do
    installers =
      for path <- task_files(),
          code(path) =~ ~r/asdf install |rustup toolchain install|rustup-init -y/,
          do: Path.relative_to(path, @ansible)

    assert Enum.sort(installers) == [
             "roles/toolchain/tasks/beam.yml",
             "roles/toolchain/tasks/rust.yml"
           ]
  end

  test "nothing installs whatever version is current" do
    for path <- task_files() do
      refute code(path) =~ ~r/rustup (self )?update|asdf (install|latest)\s+\S+\s+latest/,
             "#{Path.relative_to(path, @ansible)} installs an unpinned version"
    end
  end

  test "asdf and rustup are downloaded with a checksum" do
    assert read("inventory/group_vars/all.yml") =~ ~r/^asdf_sha256: "[0-9a-f]{64}"$/m
    assert read("roles/elixir/tasks/main.yml") =~ ~s(checksum: "sha256:{{ asdf_sha256 }}")

    assert read("roles/toolchain/tasks/rust.yml") =~
             ~s(checksum: "sha256:{{ rustup_init_sha256 }}")
  end

  test "the server's rustup is the CI image's" do
    defaults = read("roles/toolchain/defaults/main.yml")
    dockerfile = File.read!(@dockerfile)

    for {var, arg} <- [
          {"rustup_version", "RUSTUP_VERSION"},
          {"rustup_init_sha256", "RUSTUP_SHA256"}
        ] do
      assert [[_, server]] = Regex.scan(~r/^#{var}: "(.+)"$/m, defaults)
      assert [[_, image]] = Regex.scan(~r/^ARG #{arg}=(.+)$/m, dockerfile)
      assert server == image, "#{var} is #{server}, and the CI image has #{image}"
    end
  end

  # The v2.6.0 deploy failed on this: an older Erlang's `erlc` shim was on the
  # build's PATH and asked asdf for the version still being compiled.
  test "Erlang is compiled without asdf's shims or a selected version" do
    beam = read("roles/toolchain/tasks/beam.yml")
    assert [task] = Regex.run(~r/- name: Install Erlang .+?(?=\n- name:)/s, beam)
    assert task =~ ~s(environment: "{{ toolchain_erlang_build_env }}")

    defaults = read("roles/toolchain/defaults/main.yml")
    assert [env] = Regex.run(~r/^toolchain_erlang_build_env:\n(?:  .+\n)+/m, defaults)
    refute env =~ "shims"
    refute env =~ ~r/ASDF_\w+_VERSION/
    refute env =~ "ansible_facts"
  end

  test "a deploy with another Erlang, Elixir or Rust rebuilds everything" do
    deploy = read("roles/deploy/tasks/main.yml")
    assert [stamp] = Regex.run(~r/build_stamp: \|\n(?: {6}.+\n)+/, deploy)
    for tool <- ~w(erlang elixir rust), do: assert(stamp =~ "#{tool} {{ tag_")
  end
end
