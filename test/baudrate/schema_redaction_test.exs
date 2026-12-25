defmodule Baudrate.SchemaRedactionTest do
  @moduledoc """
  Gate: a schema field holding a secret, a hash of one, or ciphertext is
  `redact: true`.

  `Inspect` prints every unredacted field, and a crashing LiveView's report
  prints its whole socket — `current_user` included, and any user structs in
  assigns. Unredacted, a member able to crash their own page put a bcrypt hash
  (or a session token hash, a TOTP or key ciphertext) into the log for anyone
  who reads it. Name a new secret column by what it is and this test holds it.
  """
  use ExUnit.Case, async: true

  @secret_name ~r/(password|_hash$|secret|encrypted|private_key|^auth$|token(?!_type))/
  # Fields whose name matches but which hold nothing secret.
  @not_secret [
    {Baudrate.Content.LinkPreview, :url_hash},
    # Whether an export is encrypted, not what is in it.
    {Baudrate.DataPortability.ExportRequest, :encrypted}
  ]

  test "every secret-named schema field is redacted" do
    {:ok, modules} = :application.get_key(:baudrate, :modules)

    offenders =
      for module <- modules,
          Code.ensure_loaded?(module),
          function_exported?(module, :__schema__, 1),
          field <- module.__schema__(:fields) ++ module.__schema__(:virtual_fields),
          name = Atom.to_string(field),
          not String.ends_with?(name, "_id"),
          Regex.match?(@secret_name, name),
          {module, field} not in @not_secret,
          field not in module.__schema__(:redact_fields),
          do: {module, field}

    assert offenders == [],
           "secret-named fields print in crash reports; add `redact: true`: #{inspect(offenders)}"
  end

  test "a user's password hash does not print" do
    refute inspect(%Baudrate.Setup.User{hashed_password: "zqx-hash"}) =~ "zqx-hash"
  end
end
