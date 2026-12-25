defmodule Baudrate.Federation.HTTPSignatureTest do
  use Baudrate.DataCase, async: true

  alias Baudrate.Federation.{HTTPSignature, KeyStore, RemoteActor}

  describe "parse_signature_string/1" do
    test "parses a valid Signature header" do
      header =
        ~s[keyId="https://remote.example/users/alice#main-key",algorithm="rsa-sha256",headers="(request-target) host date digest",signature="abc123def456"]

      assert {:ok, params} = HTTPSignature.parse_signature_string(header)
      assert params["keyId"] == "https://remote.example/users/alice#main-key"
      assert params["algorithm"] == "rsa-sha256"
      assert params["headers"] == "(request-target) host date digest"
      assert params["signature"] == "abc123def456"
    end

    test "returns error when keyId is missing" do
      header = ~s[algorithm="rsa-sha256",headers="date",signature="abc123"]
      assert {:error, :invalid_signature_header} = HTTPSignature.parse_signature_string(header)
    end

    test "returns error when signature is missing" do
      header = ~s[keyId="https://remote.example/users/alice#main-key",algorithm="rsa-sha256"]
      assert {:error, :invalid_signature_header} = HTTPSignature.parse_signature_string(header)
    end

    test "defaults headers to 'date' when not specified" do
      header =
        ~s[keyId="https://remote.example/users/alice#main-key",signature="abc123"]

      assert {:ok, params} = HTTPSignature.parse_signature_string(header)
      assert params["headers"] == "date"
    end
  end

  describe "format_http_date/1" do
    test "produces valid RFC 7231 format" do
      dt = ~U[2026-02-21 10:30:45Z]
      formatted = HTTPSignature.format_http_date(dt)
      # Should be "Sat, 21 Feb 2026 10:30:45 GMT"
      assert formatted =~ ~r/\w{3}, \d{2} \w{3} \d{4} \d{2}:\d{2}:\d{2} GMT/
      assert formatted =~ "21 Feb 2026"
      assert formatted =~ "10:30:45 GMT"
    end

    test "format_http_date with different date" do
      dt = ~U[2025-12-25 00:00:00Z]
      formatted = HTTPSignature.format_http_date(dt)
      assert formatted =~ "25 Dec 2025"
      assert formatted =~ "00:00:00 GMT"
    end
  end

  describe "sign_get/3" do
    test "produces valid signature headers for GET requests" do
      {_public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://local.example/ap/site#main-key"

      headers =
        HTTPSignature.sign_get("https://remote.example/ap/users/alice", private_pem, key_id)

      assert is_binary(headers["signature"])
      assert is_binary(headers["date"])
      # host is intentionally omitted — managed by HTTPClient for DNS pinning
      refute Map.has_key?(headers, "host")
      refute Map.has_key?(headers, "digest")

      # Verify signature header format
      assert headers["signature"] =~ ~s[keyId="#{key_id}"]
      assert headers["signature"] =~ ~s[headers="(request-target) host date"]
    end

    test "sign_get round-trip can be verified" do
      {public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://local.example/ap/site#main-key"
      url = "https://remote.example/ap/users/alice"

      headers = HTTPSignature.sign_get(url, private_pem, key_id)

      # Build a mock conn with the signed headers
      conn =
        Plug.Test.conn(:get, "/ap/users/alice")
        |> Map.put(:req_headers, [
          {"host", "remote.example"},
          {"date", headers["date"]},
          {"signature", headers["signature"]}
        ])

      {:ok, sig_params} = HTTPSignature.parse_signature_header(conn)
      headers_list = String.split(sig_params["headers"], " ")
      signing_string = HTTPSignature.build_signing_string(conn, headers_list)

      {:ok, signature_bytes} = Base.decode64(sig_params["signature"])
      [entry] = :public_key.pem_decode(public_pem)
      public_key = :public_key.pem_entry_decode(entry)

      assert :public_key.verify(signing_string, :sha256, signature_bytes, public_key)
    end
  end

  describe "sign and verify round-trip" do
    test "signed request can be verified" do
      {public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://remote.example/users/alice#main-key"
      body = Jason.encode!(%{"type" => "Follow", "actor" => "https://remote.example/users/alice"})

      # Sign the request
      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, private_pem, key_id)

      # Build a mock Plug.Conn with the signed headers
      conn =
        Plug.Test.conn(:post, "/ap/inbox", body)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", headers["date"]},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, body)

      # Parse the signature header
      assert {:ok, sig_params} = HTTPSignature.parse_signature_header(conn)
      assert sig_params["keyId"] == key_id

      # Verify the digest
      assert :ok = HTTPSignature.verify_digest(conn)

      # Build the signing string and verify the signature manually
      headers_list = String.split(sig_params["headers"], " ")
      signing_string = HTTPSignature.build_signing_string(conn, headers_list)

      {:ok, signature_bytes} = Base.decode64(sig_params["signature"])

      [entry] = :public_key.pem_decode(public_pem)
      public_key = :public_key.pem_entry_decode(entry)

      assert :public_key.verify(signing_string, :sha256, signature_bytes, public_key)
    end

    test "rejects expired dates" do
      {_public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://remote.example/users/alice#main-key"
      body = "{}"

      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, private_pem, key_id)

      # Use an old date (well beyond the 300s max age)
      old_date = HTTPSignature.format_http_date(~U[2020-01-01 00:00:00Z])

      conn =
        Plug.Test.conn(:post, "/ap/inbox", body)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", old_date},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, body)

      # validate_date runs before the HTTP actor resolution step in verify/1,
      # so an expired date short-circuits with no network access.
      assert {:error, :signature_expired} = HTTPSignature.verify(conn)
    end

    test "rejects a missing date header" do
      {_public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://remote.example/users/alice#main-key"
      body = "{}"

      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, private_pem, key_id)

      conn =
        Plug.Test.conn(:post, "/ap/inbox", body)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, body)

      assert {:error, :missing_date} = HTTPSignature.verify(conn)
    end

    test "rejects an unparseable date header" do
      {_public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://remote.example/users/alice#main-key"
      body = "{}"

      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, private_pem, key_id)

      conn =
        Plug.Test.conn(:post, "/ap/inbox", body)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", "not-a-real-date"},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, body)

      assert {:error, :invalid_date} = HTTPSignature.verify(conn)

      # Shaped like a date but not one: these raised in `Date.new!`/`Time.new!`,
      # a 500 for an unauthenticated request (review finding, 2026-11-02).
      for bad <- ["Mon, 31 Feb 2026 00:00:00 GMT", "Mon, 02 Nov 2026 99:00:00 GMT"] do
        conn =
          Plug.Test.conn(:post, "/ap/inbox", body)
          |> Map.put(:req_headers, [
            {"host", "local.example"},
            {"date", bad},
            {"digest", headers["digest"]},
            {"signature", headers["signature"]},
            {"content-type", "application/activity+json"}
          ])
          |> Plug.Conn.assign(:raw_body, body)

        assert {:error, :invalid_date} = HTTPSignature.verify(conn)
      end
    end

    test "rejects bad digest (body modified after signing)" do
      {_public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://remote.example/users/alice#main-key"
      body = ~s({"type":"Follow"})

      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, private_pem, key_id)

      # Modify the body after signing
      tampered_body = ~s({"type":"Delete"})

      conn =
        Plug.Test.conn(:post, "/ap/inbox", tampered_body)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", headers["date"]},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, tampered_body)

      assert {:error, :digest_mismatch} = HTTPSignature.verify_digest(conn)
    end

    test "rejects missing required signed headers" do
      # A signature that only signs "date" but not the required headers
      header =
        ~s[keyId="https://remote.example/users/alice#main-key",algorithm="rsa-sha256",headers="date",signature="abc123"]

      {:ok, sig_params} = HTTPSignature.parse_signature_string(header)

      # The required headers are: (request-target), host, date, digest
      # Only "date" is included, so validation should fail
      signed = String.split(sig_params["headers"], " ")
      required = ["(request-target)", "host", "date", "digest"]
      missing = required -- signed

      refute missing == []
      assert "(request-target)" in missing
      assert "host" in missing
      assert "digest" in missing
    end

    test "missing digest header returns error" do
      conn =
        Plug.Test.conn(:post, "/ap/inbox", "{}")
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", HTTPSignature.format_http_date(DateTime.utc_now())},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, "{}")

      assert {:error, :missing_digest} = HTTPSignature.verify_digest(conn)
    end
  end

  describe "verify/1" do
    setup do
      {public_pem, private_pem} = KeyStore.generate_keypair()
      ap_id = "https://remote.example/users/verify-test"

      {:ok, actor} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: ap_id,
          username: "verify-test",
          domain: "remote.example",
          public_key_pem: public_pem,
          inbox: "#{ap_id}/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      {:ok, actor: actor, public_pem: public_pem, private_pem: private_pem, ap_id: ap_id}
    end

    test "succeeds with valid signed POST", %{
      private_pem: private_pem,
      ap_id: ap_id,
      actor: actor
    } do
      key_id = "#{ap_id}#main-key"
      body = Jason.encode!(%{"type" => "Follow", "actor" => ap_id})

      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, private_pem, key_id)

      conn =
        Plug.Test.conn(:post, "/ap/inbox", body)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", headers["date"]},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, body)

      assert {:ok, verified_actor} = HTTPSignature.verify(conn)
      assert verified_actor.id == actor.id
      assert verified_actor.ap_id == ap_id
    end

    # A server answers 410 for an account it deleted, and signs the `Delete` with
    # the key that went with it.
    test "a gone actor's own Delete is verified with the cached key, nothing else is", ctx do
      Repo.update_all(RemoteActor, set: [fetched_at: ~U[2020-01-01 00:00:00Z]])
      Req.Test.stub(Baudrate.Federation.HTTPClient, &Plug.Conn.send_resp(&1, 410, ""))

      delete = %{"type" => "Delete", "actor" => ctx.ap_id, "object" => ctx.ap_id}
      assert {:ok, %{ap_id: ap_id}} = HTTPSignature.verify(signed(delete, ctx))
      assert ap_id == ctx.ap_id

      other = %{delete | "object" => "https://remote.example/users/someone-else"}
      assert {:error, _} = HTTPSignature.verify(signed(other, ctx))
      assert {:error, _} = HTTPSignature.verify(signed(%{delete | "type" => "Follow"}, ctx))
    end

    defp signed(activity, ctx) do
      body = Jason.encode!(activity)
      url = "https://local.example/ap/inbox"
      headers = HTTPSignature.sign(:post, url, body, ctx.private_pem, ctx.ap_id <> "#main-key")

      Plug.Test.conn(:post, "/ap/inbox", body)
      |> Map.put(:req_headers, [
        {"host", "local.example"},
        {"date", headers["date"]},
        {"digest", headers["digest"]},
        {"signature", headers["signature"]},
        {"content-type", "application/activity+json"}
      ])
      |> Plug.Conn.assign(:raw_body, body)
    end

    test "rejects tampered body", %{private_pem: private_pem, ap_id: ap_id} do
      key_id = "#{ap_id}#main-key"
      body = Jason.encode!(%{"type" => "Follow"})
      tampered = Jason.encode!(%{"type" => "Delete"})

      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, private_pem, key_id)

      conn =
        Plug.Test.conn(:post, "/ap/inbox", tampered)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", headers["date"]},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, tampered)

      assert {:error, :digest_mismatch} = HTTPSignature.verify(conn)
    end

    test "rejects missing signature header" do
      conn =
        Plug.Test.conn(:post, "/ap/inbox", "{}")
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", HTTPSignature.format_http_date(DateTime.utc_now())},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, "{}")

      assert {:error, :missing_signature_header} = HTTPSignature.verify(conn)
    end

    test "rejects wrong signing key", %{ap_id: ap_id} do
      # Sign with a different key than what the actor has
      {_other_pub, other_priv} = KeyStore.generate_keypair()
      key_id = "#{ap_id}#main-key"
      body = Jason.encode!(%{"type" => "Follow"})

      headers =
        HTTPSignature.sign(:post, "https://local.example/ap/inbox", body, other_priv, key_id)

      conn =
        Plug.Test.conn(:post, "/ap/inbox", body)
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", headers["date"]},
          {"digest", headers["digest"]},
          {"signature", headers["signature"]},
          {"content-type", "application/activity+json"}
        ])
        |> Plug.Conn.assign(:raw_body, body)

      assert {:error, :signature_invalid} = HTTPSignature.verify(conn)
    end
  end

  describe "verify_get/1" do
    setup do
      {public_pem, private_pem} = KeyStore.generate_keypair()
      ap_id = "https://remote.example/users/get-verify"

      {:ok, actor} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: ap_id,
          username: "get-verify",
          domain: "remote.example",
          public_key_pem: public_pem,
          inbox: "#{ap_id}/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      {:ok, actor: actor, public_pem: public_pem, private_pem: private_pem, ap_id: ap_id}
    end

    test "succeeds with valid signed GET", %{private_pem: private_pem, ap_id: ap_id, actor: actor} do
      key_id = "#{ap_id}#main-key"
      url = "https://local.example/ap/users/someone"

      headers = HTTPSignature.sign_get(url, private_pem, key_id)

      conn =
        Plug.Test.conn(:get, "/ap/users/someone")
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", headers["date"]},
          {"signature", headers["signature"]}
        ])

      assert {:ok, verified_actor} = HTTPSignature.verify_get(conn)
      assert verified_actor.id == actor.id
      assert verified_actor.ap_id == ap_id
    end

    test "rejects invalid GET signature", %{ap_id: ap_id} do
      {_other_pub, other_priv} = KeyStore.generate_keypair()
      key_id = "#{ap_id}#main-key"
      url = "https://local.example/ap/users/someone"

      headers = HTTPSignature.sign_get(url, other_priv, key_id)

      conn =
        Plug.Test.conn(:get, "/ap/users/someone")
        |> Map.put(:req_headers, [
          {"host", "local.example"},
          {"date", headers["date"]},
          {"signature", headers["signature"]}
        ])

      assert {:error, :signature_invalid} = HTTPSignature.verify_get(conn)
    end
  end

  describe "hs2019 algorithm label" do
    test "sign/5 outputs hs2019 algorithm in signature header" do
      {_public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://local.example/ap/users/alice#main-key"
      body = ~s({"type":"Follow"})

      headers =
        HTTPSignature.sign(:post, "https://remote.example/ap/inbox", body, private_pem, key_id)

      assert headers["signature"] =~ ~s[algorithm="hs2019"]
      refute headers["signature"] =~ ~s[algorithm="rsa-sha256"]
    end

    test "sign_get/3 outputs hs2019 algorithm in signature header" do
      {_public_pem, private_pem} = KeyStore.generate_keypair()
      key_id = "https://local.example/ap/users/alice#main-key"

      headers =
        HTTPSignature.sign_get("https://remote.example/ap/users/bob", private_pem, key_id)

      assert headers["signature"] =~ ~s[algorithm="hs2019"]
      refute headers["signature"] =~ ~s[algorithm="rsa-sha256"]
    end
  end

  describe "public key strength" do
    # A remote instance on a short RSA modulus can have its signatures forged by
    # any third party, which would let that third party impersonate the actor to
    # this instance. A cryptographically *valid* signature under a weak key must
    # therefore still be refused.
    defp keypair(bits) do
      rsa = :public_key.generate_key({:rsa, bits, 65_537})
      {:RSAPrivateKey, :"two-prime", n, e, _, _, _, _, _, _, _} = rsa

      private_pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa)])

      public_pem =
        :public_key.pem_encode([
          :public_key.pem_entry_encode(:SubjectPublicKeyInfo, {:RSAPublicKey, n, e})
        ])

      {public_pem, private_pem}
    end

    defp insert_actor(public_pem, slug) do
      ap_id = "https://remote.example/users/#{slug}"

      {:ok, actor} =
        %RemoteActor{}
        |> RemoteActor.changeset(%{
          ap_id: ap_id,
          username: slug,
          domain: "remote.example",
          public_key_pem: public_pem,
          inbox: "#{ap_id}/inbox",
          actor_type: "Person",
          fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()

      {actor, ap_id}
    end

    defp signed_conn(private_pem, ap_id) do
      body = Jason.encode!(%{"type" => "Follow", "actor" => ap_id})

      headers =
        HTTPSignature.sign(
          :post,
          "https://local.example/ap/inbox",
          body,
          private_pem,
          "#{ap_id}#main-key"
        )

      Plug.Test.conn(:post, "/ap/inbox", body)
      |> Map.put(:req_headers, [
        {"host", "local.example"},
        {"date", headers["date"]},
        {"digest", headers["digest"]},
        {"signature", headers["signature"]},
        {"content-type", "application/activity+json"}
      ])
      |> Plug.Conn.assign(:raw_body, body)
    end

    test "rejects a cached 512-bit RSA key even when the signature itself is valid" do
      {public_pem, private_pem} = keypair(512)
      {_actor, ap_id} = insert_actor(public_pem, "weak-512")

      assert {:error, :public_key_too_weak} =
               HTTPSignature.verify(signed_conn(private_pem, ap_id))
    end

    test "rejects a cached 1024-bit RSA key" do
      {public_pem, private_pem} = keypair(1024)
      {_actor, ap_id} = insert_actor(public_pem, "weak-1024")

      assert {:error, :public_key_too_weak} =
               HTTPSignature.verify(signed_conn(private_pem, ap_id))
    end

    test "accepts a 2048-bit RSA key" do
      {public_pem, private_pem} = KeyStore.generate_keypair()
      {actor, ap_id} = insert_actor(public_pem, "strong-2048")

      assert {:ok, verified} = HTTPSignature.verify(signed_conn(private_pem, ap_id))
      assert verified.id == actor.id
    end

    test "validate_public_key_pem/1 accepts a 2048-bit key" do
      {public_pem, _private_pem} = KeyStore.generate_keypair()
      assert :ok = HTTPSignature.validate_public_key_pem(public_pem)
    end

    test "validate_public_key_pem/1 rejects a 512-bit key" do
      {public_pem, _private_pem} = keypair(512)
      assert {:error, :public_key_too_weak} = HTTPSignature.validate_public_key_pem(public_pem)
    end

    test "validate_public_key_pem/1 rejects a non-RSA key" do
      # A fixed Ed25519 SubjectPublicKeyInfo. `verify_signature/3` only ever does
      # RSA/SHA-256, so such a key could never have verified — reject it by name
      # rather than letting it through as an opaque "some key".
      pem = """
      -----BEGIN PUBLIC KEY-----
      MCowBQYDK2VwAyEAGQsb/fF/reQyzr2w6SkJn4wX0INCV47pDCNf4PpS/uU=
      -----END PUBLIC KEY-----
      """

      assert {:error, :unsupported_key_type} = HTTPSignature.validate_public_key_pem(pem)
    end

    test "validate_public_key_pem/1 rejects garbage and non-binaries" do
      assert {:error, :invalid_public_key} = HTTPSignature.validate_public_key_pem("not a pem")
      assert {:error, :invalid_public_key} = HTTPSignature.validate_public_key_pem(nil)
    end
  end
end
