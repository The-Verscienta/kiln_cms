defmodule KilnCMS.SafeFetch.PinnedTCP do
  @moduledoc false
  # `gen_tcp`'s `:tcp_module` for a connection to an IPv4 address that
  # `KilnCMS.SafeFetch` has already chosen.
  #
  # The address reaches `gen_tcp` as a string, because an HTTP client takes it
  # in the URL. `:inet_tcp` looks every string up, an address too, and that
  # lookup isn't held to the connect timeout. This reads the address itself.
  # Anything else is refused, never looked up. Everything after that is
  # `:inet_tcp`, so it is the same socket, and TLS on top of it is unchanged.
  #
  # `:tcp_module` is documented, but not which functions it calls: they are
  # the ones `gen_tcp:connect/4` uses, checked in OTP's source.

  # Not `:einval`: `gen_tcp` exits on that one.
  @doc false
  def getaddrs(address, _timer) when is_list(address) do
    case :inet.parse_ipv4strict_address(address) do
      {:ok, ip} -> {:ok, [ip]}
      {:error, _not_an_address} -> {:error, :nxdomain}
    end
  end

  def getaddrs(_address, _timer), do: {:error, :nxdomain}

  @doc false
  defdelegate getserv(port), to: :inet_tcp

  @doc false
  defdelegate connect(address, port, options, timeout), to: :inet_tcp
end
