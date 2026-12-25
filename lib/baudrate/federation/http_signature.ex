defmodule Baudrate.Federation.HTTPSignature do
  @moduledoc """
  HTTP Signature verification and signing for ActivityPub federation.

  Implements draft-cavage-http-signatures (draft-cavage-http-signatures-12).
  Outbound signatures use the `hs2019` algorithm label (RSA PKCS1v15 + SHA-256).
  Inbound verification accepts both `hs2019` and legacy `rsa-sha256`.

  **Verification** (incoming inbox requests):
    1. Parse `Signature` header
    2. Require `(request-target)`, `host`, `date`, `digest` in signed headers
    3. Validate `Date` within ±300s
    4. Validate `Digest` matches body SHA-256
    5. Resolve remote actor and verify signature with public key
    6. Reject RSA keys below 2048 bits, and any non-RSA key

  **Signing** (outgoing requests):
    1. Build signing string from required headers
    2. Sign with local actor's RSA private key
    3. Use `hs2019` algorithm label in Signature header
    4. Return `signature`, `date`, `digest` headers (NOT `host` —
       managed by `HTTPClient` for DNS-pinned connections)
  """

  alias Baudrate.Federation.ActorResolver

  @required_signed_headers ["(request-target)", "host", "date", "digest"]
  @signature_max_age_default 300

  # Minimum accepted RSA modulus for a remote actor's public key. 2048 is what
  # Mastodon generates and what `KeyStore.generate_keypair/0` produces locally.
  @min_rsa_modulus_bits 2048

  # --- Verification ---

  @doc """
  Verifies the HTTP Signature on an incoming connection.

  Returns `{:ok, %RemoteActor{}}` on success or `{:error, reason}` on failure.
  Expects `conn.assigns.raw_body` to be set by the CacheBody plug.
  """
  def verify(conn) do
    with {:ok, sig_params} <- parse_signature_header(conn),
         :ok <- validate_required_headers(sig_params),
         :ok <- validate_algorithm(sig_params),
         :ok <- validate_date(conn),
         :ok <- verify_digest(conn),
         {:ok, remote_actor} <- resolve_signer(conn, sig_params["keyId"]),
         :ok <- verify_signature(conn, sig_params, remote_actor.public_key_pem) do
      {:ok, remote_actor}
    end
  end

  # A deleted account's document is gone, so once our copy is stale it cannot be
  # refreshed and its own `Delete` was refused: everything it wrote stayed here.
  # The key we last saw answers for that one activity and nothing else.
  defp resolve_signer(conn, key_id) do
    case ActorResolver.resolve_by_key_id(key_id) do
      {:error, {:http_error, status, _}} = error when status in [404, 410] ->
        with actor_uri when is_binary(actor_uri) <- deleting_itself(conn),
             %{} = actor <- ActorResolver.cached(actor_uri) do
          {:ok, actor}
        else
          _ -> error
        end

      result ->
        result
    end
  end

  defp deleting_itself(conn) do
    case Baudrate.Federation.RemoteJSON.decode(conn.assigns[:raw_body] || "") do
      {:ok, %{"type" => "Delete", "actor" => uri, "object" => uri}} -> uri
      {:ok, %{"type" => "Delete", "actor" => uri, "object" => %{"id" => uri}}} -> uri
      _ -> nil
    end
  end

  @doc """
  Parses the Signature header value into a map of key-value pairs.
  """
  def parse_signature_header(conn) when is_struct(conn, Plug.Conn) do
    case Plug.Conn.get_req_header(conn, "signature") do
      [sig_header | _] -> parse_signature_string(sig_header)
      [] -> {:error, :missing_signature_header}
    end
  end

  @doc """
  Parses a raw Signature header string.
  """
  def parse_signature_string(header) when is_binary(header) do
    params =
      Regex.scan(~r/(\w+)="([^"]*)"/, header)
      |> Enum.map(fn [_, key, value] -> {key, value} end)
      |> Map.new()

    # A `keyId` goes into a query, and PostgreSQL raises on bytes that are not
    # UTF-8 and on a NUL.
    if String.valid?(header) and not String.contains?(header, <<0>>) and
         Map.has_key?(params, "keyId") and Map.has_key?(params, "signature") do
      # Default headers to "date" per spec
      params = Map.put_new(params, "headers", "date")
      {:ok, params}
    else
      {:error, :invalid_signature_header}
    end
  end

  @doc """
  Builds the signing string for verification or signing.
  """
  def build_signing_string(conn, headers_list) do
    headers_list
    |> Enum.map(fn
      "(request-target)" ->
        method = conn.method |> String.downcase()
        path = conn.request_path
        query = if conn.query_string != "", do: "?#{conn.query_string}", else: ""
        "(request-target): #{method} #{path}#{query}"

      header_name ->
        values = Plug.Conn.get_req_header(conn, header_name)
        "#{header_name}: #{Enum.join(values, ", ")}"
    end)
    |> Enum.join("\n")
  end

  @doc """
  Verifies the Digest header matches the SHA-256 hash of the raw body.
  """
  def verify_digest(conn) do
    raw_body = conn.assigns[:raw_body] || ""

    case Plug.Conn.get_req_header(conn, "digest") do
      ["SHA-256=" <> digest_b64 | _] ->
        computed = :crypto.hash(:sha256, raw_body) |> Base.encode64()

        if Plug.Crypto.secure_compare(computed, digest_b64) do
          :ok
        else
          {:error, :digest_mismatch}
        end

      _ ->
        {:error, :missing_digest}
    end
  end

  # --- GET Verification (Authorized Fetch) ---

  @required_signed_headers_get ["(request-target)", "host", "date"]

  @doc """
  Verifies the HTTP Signature on an incoming GET request.

  GET requests don't have a body, so `digest` is not required.
  Returns `{:ok, %RemoteActor{}}` on success or `{:error, reason}` on failure.
  """
  def verify_get(conn) do
    with {:ok, sig_params} <- parse_signature_header(conn),
         :ok <- validate_required_headers_get(sig_params),
         :ok <- validate_algorithm(sig_params),
         :ok <- validate_date(conn),
         {:ok, remote_actor} <- ActorResolver.resolve_by_key_id(sig_params["keyId"]),
         :ok <- verify_signature(conn, sig_params, remote_actor.public_key_pem) do
      {:ok, remote_actor}
    end
  end

  @doc """
  Whether the request's `Host` is this site's.

  The signature covers the `host` header, but verifying it does not compare the
  value with ours: a request another server legitimately received could be
  replayed to us, within the date window, by sending its original `Host` (nginx
  forwards `$host` as given). Both signature plugs ask this before verifying.
  """
  @spec addressed_to_us?(Plug.Conn.t()) :: boolean()
  def addressed_to_us?(conn) do
    ours = BaudrateWeb.Endpoint.config(:url)[:host] |> to_string() |> String.downcase()

    case Plug.Conn.get_req_header(conn, "host") do
      [host] -> host |> strip_port() |> String.downcase() == ours
      _ -> false
    end
  end

  defp strip_port("[" <> _ = host), do: host |> String.split("]") |> hd() |> Kernel.<>("]")
  defp strip_port(host), do: host |> String.split(":") |> hd()

  defp validate_required_headers_get(%{"headers" => headers_str}) do
    signed = String.split(headers_str, " ")
    missing = @required_signed_headers_get -- signed

    if missing == [] do
      :ok
    else
      {:error, {:missing_signed_headers, missing}}
    end
  end

  # --- Signing ---

  @doc """
  Signs an outgoing HTTP request and returns a map of headers to include.

  Returns a map with `"signature"`, `"date"`, and `"digest"` keys.
  The `"host"` header is intentionally omitted — it is managed by `HTTPClient`
  to support DNS-pinned connections.
  """
  def sign(method, url, body, private_key_pem, key_id) do
    uri = URI.parse(url)
    now = format_http_date(DateTime.utc_now())
    digest = "SHA-256=" <> (body |> then(&:crypto.hash(:sha256, &1)) |> Base.encode64())
    host = uri.host

    path = uri.path || "/"
    query = if uri.query, do: "?#{uri.query}", else: ""
    target = "#{String.downcase(to_string(method))} #{path}#{query}"

    signing_string =
      [
        "(request-target): #{target}",
        "host: #{host}",
        "date: #{now}",
        "digest: #{digest}"
      ]
      |> Enum.join("\n")

    {:ok, private_key} = decode_private_key(private_key_pem)
    signature = :public_key.sign(signing_string, :sha256, private_key) |> Base.encode64()

    sig_header =
      ~s[keyId="#{key_id}",algorithm="hs2019",headers="(request-target) host date digest",signature="#{signature}"]

    %{
      "signature" => sig_header,
      "date" => now,
      "digest" => digest
    }
  end

  @doc """
  Signs an outgoing HTTP GET request and returns a map of headers to include.

  Returns a map with `"signature"` and `"date"` keys.
  GET requests don't have a body, so no `digest` is included.
  The `"host"` header is intentionally omitted — it is managed by `HTTPClient`
  to support DNS-pinned connections.
  """
  def sign_get(url, private_key_pem, key_id) do
    uri = URI.parse(url)
    now = format_http_date(DateTime.utc_now())
    host = uri.host

    path = uri.path || "/"
    query = if uri.query, do: "?#{uri.query}", else: ""
    target = "get #{path}#{query}"

    signing_string =
      [
        "(request-target): #{target}",
        "host: #{host}",
        "date: #{now}"
      ]
      |> Enum.join("\n")

    {:ok, private_key} = decode_private_key(private_key_pem)
    signature = :public_key.sign(signing_string, :sha256, private_key) |> Base.encode64()

    sig_header =
      ~s[keyId="#{key_id}",algorithm="hs2019",headers="(request-target) host date",signature="#{signature}"]

    %{
      "signature" => sig_header,
      "date" => now
    }
  end

  # --- Private ---

  defp validate_required_headers(%{"headers" => headers_str}) do
    signed = String.split(headers_str, " ")
    missing = @required_signed_headers -- signed

    if missing == [] do
      :ok
    else
      {:error, {:missing_signed_headers, missing}}
    end
  end

  defp validate_algorithm(%{"algorithm" => algo}) when algo in ["rsa-sha256", "hs2019"], do: :ok
  defp validate_algorithm(%{"algorithm" => _}), do: {:error, :unsupported_algorithm}
  # If algorithm is not specified, default to rsa-sha256 per spec
  defp validate_algorithm(_), do: :ok

  defp validate_date(conn) do
    case Plug.Conn.get_req_header(conn, "date") do
      [date_str | _] ->
        case parse_http_date(date_str) do
          {:ok, date} ->
            max_age = signature_max_age()
            age = abs(DateTime.diff(DateTime.utc_now(), date, :second))

            if age <= max_age do
              :ok
            else
              {:error, :signature_expired}
            end

          {:error, _} ->
            {:error, :invalid_date}
        end

      [] ->
        {:error, :missing_date}
    end
  end

  defp verify_signature(conn, sig_params, public_key_pem) do
    headers_list = String.split(sig_params["headers"], " ")
    signing_string = build_signing_string(conn, headers_list)

    case Base.decode64(sig_params["signature"]) do
      {:ok, signature_bytes} ->
        case decode_public_key(public_key_pem) do
          {:ok, public_key} ->
            if :public_key.verify(signing_string, :sha256, signature_bytes, public_key) do
              :ok
            else
              {:error, :signature_invalid}
            end

          {:error, _} = err ->
            err
        end

      :error ->
        {:error, :invalid_signature_encoding}
    end
  end

  @doc """
  Validates that a PEM-encoded public key is an RSA key of at least
  #{@min_rsa_modulus_bits} bits.

  Used by `Baudrate.Federation.ActorResolver` at ingest time so a weak key is
  never cached, and by `decode_public_key/1` at verification time so keys cached
  before this check existed are rejected too.

  Returns `:ok`, `{:error, :public_key_too_weak}`,
  `{:error, :unsupported_key_type}`, or `{:error, :invalid_public_key}`.
  """
  @spec validate_public_key_pem(String.t() | any()) ::
          :ok | {:error, :public_key_too_weak | :unsupported_key_type | :invalid_public_key}
  def validate_public_key_pem(pem) when is_binary(pem) do
    case decode_public_key(pem) do
      {:ok, _key} -> :ok
      {:error, _reason} = error -> error
    end
  end

  def validate_public_key_pem(_), do: {:error, :invalid_public_key}

  # A remote instance presenting a short RSA modulus makes its own signatures
  # forgeable by any third party, which would let that third party impersonate
  # the actor to this instance. `pem_entry_decode/1` already returns an
  # `{:RSAPublicKey, n, e}` tuple for the `SubjectPublicKeyInfo` PEM that
  # Mastodon (and `KeyStore.generate_keypair/0`) publish, so there is no
  # separate SPKI clause to handle.
  defp decode_public_key(pem) do
    with [entry | _] <- :public_key.pem_decode(pem),
         key <- :public_key.pem_entry_decode(entry),
         :ok <- check_key_strength(key) do
      {:ok, key}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_public_key}
    end
  rescue
    _ -> {:error, :invalid_public_key}
  end

  defp check_key_strength({:RSAPublicKey, modulus, _exponent})
       when is_integer(modulus) and modulus > 0 do
    if modulus_bits(modulus) >= @min_rsa_modulus_bits do
      :ok
    else
      {:error, :public_key_too_weak}
    end
  end

  # Non-RSA keys (Ed25519, EC) could never have verified anyway —
  # `verify_signature/3` only does RSA/SHA-256 — so reject them explicitly
  # rather than letting them through as an opaque "some key".
  defp check_key_strength(_), do: {:error, :unsupported_key_type}

  # Exact bit length. Avoids the float rounding that `:math.log2/1` would
  # introduce right at the 2048-bit boundary.
  defp modulus_bits(modulus), do: modulus |> Integer.to_string(2) |> byte_size()

  defp decode_private_key(pem) do
    [entry | _] = :public_key.pem_decode(pem)
    {:ok, :public_key.pem_entry_decode(entry)}
  rescue
    _ -> {:error, :invalid_private_key}
  end

  defp signature_max_age do
    Application.get_env(:baudrate, Baudrate.Federation, [])
    |> Keyword.get(:signature_max_age, @signature_max_age_default)
  end

  @doc false
  def format_http_date(datetime) do
    Calendar.strftime(datetime, "%a, %d %b %Y %H:%M:%S GMT")
  end

  defp parse_http_date(date_str) do
    # Parse RFC 7231 date format: "Sun, 06 Nov 1994 08:49:37 GMT"
    months = %{
      "Jan" => 1,
      "Feb" => 2,
      "Mar" => 3,
      "Apr" => 4,
      "May" => 5,
      "Jun" => 6,
      "Jul" => 7,
      "Aug" => 8,
      "Sep" => 9,
      "Oct" => 10,
      "Nov" => 11,
      "Dec" => 12
    }

    case Regex.run(
           ~r/\w+,\s+(\d{2})\s+(\w{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s+GMT/,
           date_str
         ) do
      [_, day, month_str, year, hour, min, sec] ->
        month = Map.get(months, month_str)

        # `new/3`, not `new!/3`: the digits are only shaped by the regex, and
        # "31 Feb" or hour 99 raised — a 500 for an unauthenticated request,
        # since the date is checked before any key is fetched.
        with month when is_integer(month) <- month || {:error, :invalid_month},
             {:ok, date} <-
               Date.new(String.to_integer(year), month, String.to_integer(day)),
             {:ok, time} <-
               Time.new(String.to_integer(hour), String.to_integer(min), String.to_integer(sec)) do
          DateTime.new(date, time)
        else
          {:error, :invalid_month} = error -> error
          {:error, _} -> {:error, :invalid_date}
        end

      _ ->
        {:error, :unparseable_date}
    end
  end
end
