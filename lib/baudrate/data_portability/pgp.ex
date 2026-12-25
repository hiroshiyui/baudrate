defmodule Baudrate.DataPortability.PGP do
  @moduledoc """
  Rustler NIF bindings to the `baudrate_pgp` crate, which encrypts a file to
  OpenPGP public keys with [rPGP](https://github.com/rpgp/rpgp) (ADR 0103).

  Encryption is all it does. It checks no signature on a message, holds no
  secret key, and is reached only through `Baudrate.DataPortability.Encryption`.
  A subkey the primary key did not sign, or one that is revoked, expired or for
  signing only, is never encrypted to.
  """

  use Rustler, otp_app: :baudrate, crate: "baudrate_pgp"

  @type key_error :: :invalid | :revoked | :expired | :cannot_encrypt

  @doc """
  Whether the armored key can be encrypted to at `now` (unix seconds). Returns
  `{:ok, fingerprint}` in upper-case hexadecimal, or `{:error, reason}`.
  """
  @spec check_key(String.t(), non_neg_integer()) :: {:ok, String.t()} | {:error, key_error()}
  def check_key(_armored, _now), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Encrypts the file at `source` to every armored key, into a new file at
  `target` with mode 0600. Fails when `target` exists or any key is unusable.
  """
  @spec encrypt_file([String.t()], String.t(), String.t(), non_neg_integer()) ::
          :ok | {:error, String.t()}
  def encrypt_file(_keys, _source, _target, _now), do: :erlang.nif_error(:nif_not_loaded)
end
