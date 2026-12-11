defmodule SpiffeEx.WorkloadAPI.GrpcAdapterTest do
  use ExUnit.Case, async: false

  alias SpiffeEx.Proto.Workload.{JWTSVID, JWTSVIDResponse, SpiffeWorkloadAPI}
  alias SpiffeEx.WorkloadAPI.GrpcAdapter

  defmodule FakeServer do
    use GRPC.Server, service: SpiffeWorkloadAPI.Service

    def fetch_jwtsvid(request, _stream) do
      case request.audience do
        ["boom"] ->
          raise GRPC.RPCError, status: :unavailable, message: "boom"

        ["bad"] ->
          %JWTSVIDResponse{svids: [%JWTSVID{spiffe_id: "spiffe://x/y", svid: "not-a-jwt"}]}

        _ ->
          exp = System.os_time(:second) + 300
          header = Base.url_encode64(~s({"alg":"HS256","typ":"JWT"}), padding: false)
          payload = Base.url_encode64(~s({"sub":"s","exp":#{exp}}), padding: false)

          %JWTSVIDResponse{
            svids: [%JWTSVID{spiffe_id: "spiffe://x/y", svid: "#{header}.#{payload}.sig"}]
          }
      end
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:grpc)

    if is_nil(Process.whereis(GRPC.Client.Supervisor)),
      do: start_supervised!({GRPC.Client.Supervisor, []})

    {:ok, l} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(l)
    :gen_tcp.close(l)
    {:ok, _pid, ^port} = GRPC.Server.start(FakeServer, port)
    on_exit(fn -> GRPC.Server.stop(FakeServer) end)
    {:ok, endpoint: "127.0.0.1:#{port}"}
  end

  defp client_connections do
    GRPC.Client.Supervisor
    |> DynamicSupervisor.count_children()
    |> Map.fetch!(:active)
  end

  # Disconnect is asynchronous enough that the supervisor may lag briefly.
  defp settled_connections(expected, tries \\ 50) do
    n = client_connections()

    if n <= expected or tries == 0 do
      n
    else
      Process.sleep(20)
      settled_connections(expected, tries - 1)
    end
  end

  test "successful fetches do not leak client connections", %{endpoint: ep} do
    before = client_connections()

    for _ <- 1..10 do
      assert {:ok, %SpiffeEx.SVID{}} = GrpcAdapter.fetch_jwt_svid(ep, ["a"], [])
    end

    assert settled_connections(before) == before
  end

  test "empty-audience fetches do not leak client connections", %{endpoint: ep} do
    before = client_connections()

    for _ <- 1..5 do
      assert {:ok, %SpiffeEx.SVID{}} = GrpcAdapter.fetch_jwt_svid(ep, [], [])
    end

    assert settled_connections(before) == before
  end

  test "RPC error path does not leak client connections", %{endpoint: ep} do
    before = client_connections()

    for _ <- 1..5 do
      assert {:error, :workload_api_unavailable} = GrpcAdapter.fetch_jwt_svid(ep, ["boom"], [])
    end

    assert settled_connections(before) == before
  end

  test "unparseable SVID path does not leak client connections", %{endpoint: ep} do
    before = client_connections()

    for _ <- 1..5 do
      assert {:error, :workload_api_unavailable} = GrpcAdapter.fetch_jwt_svid(ep, ["bad"], [])
    end

    assert settled_connections(before) == before
  end
end
