defmodule Baudrate.PGPKeys do
  @moduledoc """
  OpenPGP keys for the encrypted export tests (ADR 0103): fixed public blocks, and
  a throwaway `gpg` keyring for tests tagged `:gpg`, which `test_helper.exs`
  excludes where `gpg` is not installed (the CI image has none).
  """

  alias Baudrate.Auth.RecoveryContact
  alias Baudrate.Repo

  @doc "A new keyring directory, removed when the test ends."
  def keyring do
    # Short: gpg-agent's socket path is limited to about 100 characters.
    home = Path.join(System.tmp_dir!(), "bdgpg-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    File.chmod!(home, 0o700)

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("gpgconf", ["--homedir", home, "--kill", "all"], stderr_to_stdout: true)
      File.rm_rf(home)
    end)

    home
  end

  @doc "One of the public keys in `test/support/fixtures/pgp`, by name."
  def fixture(name),
    do:
      [__DIR__, "fixtures", "pgp", "#{name}.asc"] |> Path.join() |> File.read!() |> String.trim()

  @doc "Generates a key in `home` and returns its armored public block."
  def generate(home, uid) do
    gpg!(home, ["--passphrase", "", "--quick-gen-key", uid, "default", "default", "0"])
    gpg!(home, ["--armor", "--export", uid])
  end

  @doc "Decrypts `path` with the keyring's secret key."
  def decrypt!(home, path), do: gpg!(home, ["--decrypt", path])

  def gpg!(home, args) do
    {output, status} =
      System.cmd(
        "sh",
        ["-c", ~s(exec gpg "$@" 2>"$0"), Path.join(home, "stderr")] ++
          ["--homedir", home, "--batch", "--yes", "--pinentry-mode", "loopback"] ++ args
      )

    if status != 0, do: raise("gpg failed: #{File.read!(Path.join(home, "stderr"))}")
    output
  end

  @doc "Registers `armored` as a recovery contact of `user` with `status`."
  def contact!(user, armored, status \\ "verified") do
    %RecoveryContact{}
    |> RecoveryContact.changeset(
      %{
        "email" => "m#{System.unique_integer([:positive])}@example.org",
        "pgp_public_key" => armored
      },
      user
    )
    |> Ecto.Changeset.change(
      status: status,
      verified_at: if(status == "verified", do: DateTime.utc_now(:second))
    )
    |> Repo.insert!()
  end
end
