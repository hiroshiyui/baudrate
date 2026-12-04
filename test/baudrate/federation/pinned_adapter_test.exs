defmodule Baudrate.Federation.PinnedAdapterTest do
  # Not async: the leak test counts node-wide atoms and Finch instances.
  use ExUnit.Case, async: false

  alias Baudrate.Federation.{HTTPClient, PinnedAdapter}

  defmodule Origin do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%Plug.Conn{request_path: "/host"} = conn, _opts),
      do: send_resp(conn, 200, get_req_header(conn, "host") |> Enum.join(","))

    def call(%Plug.Conn{request_path: "/echo"} = conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      send_resp(conn, 201, "#{conn.method} #{conn.query_string} #{body}")
    end

    def call(%Plug.Conn{request_path: "/big"} = conn, _opts) do
      conn = send_chunked(conn, 200)

      Enum.reduce_while(1..1_000, conn, fn _, conn ->
        case chunk(conn, :binary.copy("x", 1_024)) do
          {:ok, conn} -> {:cont, conn}
          {:error, _} -> {:halt, conn}
        end
      end)
    end

    def call(%Plug.Conn{request_path: "/slow"} = conn, _opts) do
      conn = send_chunked(conn, 200)

      Enum.reduce_while(1..50, conn, fn _, conn ->
        Process.sleep(100)

        case chunk(conn, "x") do
          {:ok, conn} -> {:cont, conn}
          {:error, _} -> {:halt, conn}
        end
      end)
    end
  end

  setup do
    pid = start_supervised!({Bandit, plug: Origin, scheme: :http, ip: :loopback, port: 0})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{base: "http://127.0.0.1:#{port}"}
  end

  defp request(url, hostname, opts \\ []) do
    [
      url: url,
      adapter: PinnedAdapter.new(hostname, connect_timeout: 1_000),
      retry: false,
      redirect: false,
      decode_body: false,
      compressed: false
    ]
    |> Keyword.merge(opts)
    |> Req.request()
  end

  test "dials the IP in the URL and presents the original hostname as Host", %{base: base} do
    # Mint adds the port to a default Host when it is not the scheme's own.
    assert {:ok, %Req.Response{status: 200, body: "peer.example:" <> _port}} =
             request(base <> "/host", "peer.example")
  end

  test "sends method, query and body", %{base: base} do
    assert {:ok, %Req.Response{status: 201, body: "POST a=1 payload"}} =
             request(base <> "/echo?a=1", "peer.example", method: :post, body: "payload")
  end

  test "refuses a URL whose host is a name: the adapter never resolves" do
    assert {:error, %Req.TransportError{reason: :not_an_ip_address}} =
             request("http://localhost:1/host", "localhost")
  end

  test "a function collector can halt the stream", %{base: base} do
    into = fn {:data, chunk}, {req, resp} ->
      size = Req.Response.get_private(resp, :size, 0) + byte_size(chunk)
      resp = Req.Response.put_private(resp, :size, size)
      if size > 10_000, do: {:halt, {req, resp}}, else: {:cont, {req, resp}}
    end

    assert {:ok, resp} = request(base <> "/big", "peer.example", into: into)
    size = Req.Response.get_private(resp, :size)
    assert size > 10_000 and size < 1_024_000
  end

  test "request_timeout bounds the whole exchange, not each read", %{base: base} do
    # The server writes a byte every 100 ms for 5 s: each read is quick.
    {elapsed, result} =
      :timer.tc(fn ->
        request(base <> "/slow", "peer.example", receive_timeout: 1_000, request_timeout: 400)
      end)

    assert {:error, %{reason: :timeout}} = result
    assert elapsed < 2_000_000
  end

  test "distinct hostnames start no Finch instance and leak no atoms", %{base: base} do
    # Warm up: load every module the path touches.
    {:ok, _} = request(base <> "/host", "warm.example")

    finch_before = DynamicSupervisor.count_children(Req.FinchSupervisor).active
    atoms_before = :erlang.system_info(:atom_count)

    for i <- 1..100 do
      assert {:ok, %Req.Response{status: 200}} = request(base <> "/host", "h#{i}.example")
    end

    assert DynamicSupervisor.count_children(Req.FinchSupervisor).active == finch_before
    # Req's Finch adapter added ~24 atoms per hostname; allow incidental noise.
    assert :erlang.system_info(:atom_count) - atoms_before < 50
  end

  test "HTTPClient pins through the adapter, never per-host connect_options" do
    resolved = %{
      ip: {93, 184, 215, 14},
      host: "peer.example",
      uri: URI.parse("https://peer.example/a")
    }

    opts = HTTPClient.build_pinned_opts(resolved, [], http_connect_timeout: 1_000)

    refute Keyword.has_key?(opts, :connect_options)
    refute Keyword.has_key?(opts, :finch)
    assert is_function(opts[:adapter], 1)
    assert opts[:url] == "https://93.184.215.14/a"
    assert {"host", "peer.example"} in opts[:headers]
  end
end
