defmodule Baudrate.Federation.PinnedAdapter do
  @moduledoc """
  The Req adapter behind `Baudrate.Federation.HTTPClient`: one Mint connection
  per request, never pooled.

  It dials the IP address in the request URL, the one `HTTPClient` resolved and
  checked against `HTTPClient.private_ip?/1`, and never resolves a name itself:
  a URL whose host is not an IP literal is refused. TLS SNI, certificate
  verification and the default `Host` header use the original hostname given to
  `new/2`.

  ## Why not Req's Finch adapter

  Pinning needs a per-host `server_name_indication`. Given per-request
  `connect_options`, Req starts a new Finch instance under
  `Req.FinchSupervisor`, named by a fresh atom, for every distinct value and
  never stops it: each hostname fetched cost a process tree and about two dozen
  atoms for the life of the node. A forged `keyId` on a fresh subdomain reaches a
  fetch before its signature is checked, so any sender could walk the atom table
  to its limit and crash the node. One-shot connections leave nothing behind.

  ## Supported options

  `:receive_timeout` bounds each read; `:request_timeout` bounds the whole
  exchange, connect included. A function `:into` collector receives
  `{:data, chunk}` and may `{:halt, _}`, which closes the connection at once;
  with no `:into` the body is accumulated into the response.
  """

  @default_receive_timeout 15_000

  @type adapter :: (Req.Request.t() -> {Req.Request.t(), Req.Response.t() | Exception.t()})

  @doc """
  Returns a Req `:adapter` that presents `hostname` for SNI, certificate
  verification and `Host`.

  ## Options

    * `:connect_timeout` — TCP and TLS handshake timeout in ms (required)
  """
  @spec new(String.t(), keyword()) :: adapter()
  def new(hostname, opts) when is_binary(hostname) do
    connect_timeout = Keyword.fetch!(opts, :connect_timeout)
    fn request -> run(request, hostname, connect_timeout) end
  end

  defp run(%Req.Request{url: %URI{} = uri} = request, hostname, connect_timeout) do
    deadline = deadline(request.options[:request_timeout])

    case connect(uri, hostname, bounded(connect_timeout, deadline)) do
      {:ok, conn} ->
        try do
          send_request(conn, request, uri, deadline)
        after
          Mint.HTTP.close(conn)
        end

      {:error, exception} ->
        {request, exception}
    end
  end

  defp connect(%URI{scheme: scheme, host: host, port: port}, hostname, timeout) do
    with {:ok, scheme} <- scheme(scheme),
         {:ok, address} <- ip_literal(host) do
      transport_opts =
        [timeout: timeout] ++ if(tuple_size(address) == 8, do: [inet6: true], else: [])

      case Mint.HTTP.connect(scheme, address, port,
             hostname: hostname,
             protocols: [:http1],
             mode: :passive,
             transport_opts: transport_opts
           ) do
        {:ok, conn} -> {:ok, conn}
        {:error, exception} -> {:error, exception}
      end
    end
  end

  defp scheme("https"), do: {:ok, :https}
  defp scheme("http"), do: {:ok, :http}
  defp scheme(_), do: {:error, Req.TransportError.exception(reason: :unsupported_scheme)}

  # Never resolve here: the address was resolved and vetted by the caller.
  defp ip_literal(host) when is_binary(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} -> {:ok, address}
      {:error, _} -> {:error, Req.TransportError.exception(reason: :not_an_ip_address)}
    end
  end

  defp ip_literal(_host), do: {:error, Req.TransportError.exception(reason: :not_an_ip_address)}

  defp send_request(conn, request, uri, deadline) do
    method = request.method |> Atom.to_string() |> String.upcase()
    headers = for {name, values} <- request.headers, value <- List.wrap(values), do: {name, value}

    case Mint.HTTP.request(conn, method, path(uri), headers, body(request.body)) do
      {:ok, conn, ref} ->
        state = %{ref: ref, status: nil, response: nil}
        receive_loop(conn, request, state, deadline)

      {:error, _conn, exception} ->
        {request, exception}
    end
  end

  defp path(%URI{path: path, query: query}) do
    path = if path in [nil, ""], do: "/", else: path
    if query in [nil, ""], do: path, else: path <> "?" <> query
  end

  defp body(nil), do: nil
  defp body(body) when is_binary(body) or is_list(body), do: body

  defp receive_loop(conn, request, state, deadline) do
    receive_timeout = request.options[:receive_timeout] || @default_receive_timeout

    case bounded(receive_timeout, deadline) do
      0 ->
        {request, Req.TransportError.exception(reason: :timeout)}

      timeout ->
        case Mint.HTTP.recv(conn, 0, timeout) do
          {:ok, conn, responses} ->
            case handle_responses(responses, request, state) do
              {:cont, request, state} -> receive_loop(conn, request, state, deadline)
              {:done, request, response} -> {request, response}
              {:error, request, exception} -> {request, exception}
            end

          {:error, _conn, exception, _responses} ->
            {request, exception}
        end
    end
  end

  defp handle_responses([], request, state), do: {:cont, request, state}

  defp handle_responses([{:status, ref, status} | rest], request, %{ref: ref} = state),
    do: handle_responses(rest, request, %{state | status: status})

  # Informational (1xx) heads precede the real one; trailers follow it.
  defp handle_responses([{:headers, ref, headers} | rest], request, %{ref: ref} = state) do
    state =
      if is_nil(state.response) and state.status >= 200,
        do: %{state | response: Req.Response.new(status: state.status, headers: headers)},
        else: state

    handle_responses(rest, request, state)
  end

  defp handle_responses([{:data, ref, chunk} | rest], request, %{ref: ref} = state) do
    case collect(chunk, request, state.response) do
      {:cont, request, response} -> handle_responses(rest, request, %{state | response: response})
      {:halt, request, response} -> {:done, request, response}
    end
  end

  defp handle_responses([{:done, ref} | _rest], request, %{ref: ref, response: response}) do
    case response do
      %Req.Response{} -> {:done, request, response}
      nil -> {:error, request, Req.TransportError.exception(reason: :closed)}
    end
  end

  defp handle_responses([{:error, ref, exception} | _rest], request, %{ref: ref}),
    do: {:error, request, exception}

  defp handle_responses([_other | rest], request, state),
    do: handle_responses(rest, request, state)

  defp collect(chunk, %Req.Request{into: into} = request, response) when is_function(into, 2) do
    case into.({:data, chunk}, {request, response}) do
      {:cont, {request, response}} -> {:cont, request, response}
      {:halt, {request, response}} -> {:halt, request, response}
    end
  end

  defp collect(chunk, %Req.Request{into: nil} = request, %Req.Response{body: body} = response),
    do: {:cont, request, %{response | body: body <> chunk}}

  defp deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: System.monotonic_time(:millisecond) + timeout

  defp deadline(_), do: :infinity

  # `timeout`, cut short by what is left before the whole-request deadline.
  defp bounded(timeout, :infinity), do: timeout

  defp bounded(timeout, deadline),
    do: min(timeout, max(deadline - System.monotonic_time(:millisecond), 0))
end
