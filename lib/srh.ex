defmodule Srh do
  use Application

  @default_port Application.fetch_env!(:srh, :port)

  def start(_type, _args) do
    {port, ""} = Integer.parse(System.get_env("SRH_PORT", Integer.to_string(@default_port))) # Remains @default_port for backwards compatibility

    IO.puts("Using port #{port}")

    configure_redis_connections()

    children = [
      Srh.Auth.TokenResolver,
      {GenRegistry, worker_module: Srh.Redis.Client},
      {
        Plug.Cowboy,
        scheme: :http,
        plug: Srh.Http.BaseRouter,
        options: [
          port: port,
          net: check_inet_mode()
        ]
      }
    ]

    opts = [strategy: :one_for_one, name: Srh.Supervisor]

    Supervisor.start_link(children, opts)
  end

  defp check_inet_mode() do
    ipv6 = System.get_env("SRH_IPV6", "false")
    do_check_inet_mode(ipv6)
  end

  defp do_check_inet_mode("true") do
    IO.puts("Using ipv6.")
    :inet6
  end

  defp do_check_inet_mode(_), do: :inet

  # Linux socket option numbers (netinet/tcp.h)
  @ipproto_tcp 6
  @tcp_keepidle 4
  @tcp_keepintvl 5
  @tcp_keepcnt 6
  @tcp_user_timeout 18

  # Keepalive probe interval and count once the idle time is reached
  @keepalive_interval_seconds 10
  @keepalive_probes 3

  defp configure_redis_connections() do
    command_timeout = env_integer("SRH_COMMAND_TIMEOUT_MS", 5_000, 1)
    keepalive_idle = env_integer("SRH_TCP_KEEPALIVE_IDLE_SECONDS", 30, 0)
    user_timeout = env_integer("SRH_TCP_USER_TIMEOUT_MS", 15_000, 0)

    Application.put_env(:srh, :command_timeout, command_timeout)
    IO.puts("Using Redis command timeout #{command_timeout} ms")

    configure_redis_socket_options(:os.type(), keepalive_idle, user_timeout)
  end

  # Let the kernel drop a Redis connection that stops answering within seconds,
  # instead of after its default retransmission limit (about 15 minutes on Linux):
  # keepalive probes an idle connection, and TCP_USER_TIMEOUT drops a connection
  # whose data or probes stay unacknowledged for that long.
  # Redix rejects raw options in :socket_opts for TLS connections, so they are set
  # as the default for every outgoing connection. SRH only connects out to Redis.
  defp configure_redis_socket_options({:unix, :linux}, keepalive_idle, user_timeout) do
    keepalive_options =
      case keepalive_idle do
        0 ->
          []

        seconds ->
          [
            {:keepalive, true},
            {:raw, @ipproto_tcp, @tcp_keepidle, <<seconds::native-32>>},
            {:raw, @ipproto_tcp, @tcp_keepintvl, <<@keepalive_interval_seconds::native-32>>},
            {:raw, @ipproto_tcp, @tcp_keepcnt, <<@keepalive_probes::native-32>>}
          ]
      end

    user_timeout_options =
      case user_timeout do
        0 -> []
        milliseconds -> [{:raw, @ipproto_tcp, @tcp_user_timeout, <<milliseconds::native-32>>}]
      end

    defaults = Application.get_env(:kernel, :inet_default_connect_options, [])

    Application.put_env(
      :kernel,
      :inet_default_connect_options,
      defaults ++ keepalive_options ++ user_timeout_options
    )

    IO.puts(
      "Using TCP keepalive idle #{keepalive_idle} s and TCP user timeout #{user_timeout} ms for Redis connections (0 = off)"
    )
  end

  defp configure_redis_socket_options(_os, _keepalive_idle, _user_timeout) do
    IO.puts("TCP keepalive and user timeout settings are only applied on Linux")
  end

  defp env_integer(name, default, min) do
    case System.get_env(name) do
      nil ->
        default

      value ->
        case Integer.parse(value) do
          {integer, ""} when integer >= min -> integer
          _ -> raise ArgumentError, "#{name} must be an integer >= #{min}, got: #{inspect(value)}"
        end
    end
  end
end
