defmodule PhoenixKitAutomation.UrlGuard do
  @moduledoc """
  Which addresses the HTTP request node may call: `http` / `https` to a host
  whose every resolved address is public. Loopback, private (RFC 1918, ULA),
  link-local (the cloud metadata address included), CGNAT, multicast and
  unspecified addresses are refused, and so is a name that does not resolve.

  `config :phoenix_kit_automation, allow_internal_urls: true` lifts it (a
  self-hosted service on the same network, tests). The check runs when the
  call is made and again on every redirect; a name that resolves differently
  between the check and the connection (DNS rebinding) is out of its reach.
  """

  import Bitwise

  @doc "`:ok`, or `{:error, reason}` for a URL the node must not call."
  @spec check(String.t()) :: :ok | {:error, term()}
  def check(url) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme not in ["http", "https"] -> {:error, :unsupported_scheme}
      uri.host in [nil, ""] -> {:error, :no_host}
      Application.get_env(:phoenix_kit_automation, :allow_internal_urls, false) -> :ok
      true -> check_host(uri.host)
    end
  end

  def check(_), do: {:error, :no_host}

  defp check_host(host) do
    host = host |> String.trim_leading("[") |> String.trim_trailing("]")

    case String.valid?(host) and addresses(host) do
      false -> {:error, :no_host}
      [] -> {:error, :unresolved_host}
      addrs -> if Enum.all?(addrs, &public?/1), do: :ok, else: {:error, :internal_address}
    end
  end

  defp addresses(host) do
    charlist = String.to_charlist(host)

    case :inet.parse_address(charlist) do
      {:ok, ip} ->
        [ip]

      _ ->
        v4 =
          case :inet.getaddrs(charlist, :inet),
            do: (
              {:ok, l} -> l
              _ -> []
            )

        v6 =
          case :inet.getaddrs(charlist, :inet6),
            do: (
              {:ok, l} -> l
              _ -> []
            )

        v4 ++ v6
    end
  end

  @doc false
  def public?({a, b, c, _d}), do: not special_v4?(a, b, c)

  # IPv6 forms that carry an IPv4 address are judged by it: mapped
  # (::ffff:a.b.c.d), NAT64 (64:ff9b::a.b.c.d) and 6to4 (2002:aabb:ccdd::).
  # Teredo (2001:0::/32) scrambles its address, so it is refused outright,
  # and so is the deprecated IPv4-compatible form (::a.b.c.d): it falls
  # through to the general rule below, which refuses everything outside
  # global unicast (fail-closed).
  # Everything else outside global unicast (2000::/3) is refused, and in it
  # the special blocks of 2001::/23 (Teredo, benchmarking, ORCHID…) and the
  # documentation block.
  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: public?(v4(hi, lo))
  def public?({0x64, 0xFF9B, 0, 0, 0, 0, hi, lo}), do: public?(v4(hi, lo))
  def public?({0x2002, hi, lo, _, _, _, _, _}), do: public?(v4(hi, lo))

  def public?({a, b, _, _, _, _, _, _}) do
    (a &&& 0xE000) == 0x2000 and not (a == 0x2001 and b < 0x0200) and
      not (a == 0x2001 and b == 0x0DB8) and a != 0x2002
  end

  def public?(_), do: false

  # IPv4 blocks that are not public: this network, private, loopback, CGNAT,
  # link-local, the IETF and documentation blocks, benchmarking, multicast
  # and reserved.
  defp special_v4?(a, _b, _c) when a == 0 or a == 10 or a == 127 or a >= 224, do: true
  defp special_v4?(a, b, _c) when a == 100 and b >= 64 and b <= 127, do: true
  defp special_v4?(a, b, _c) when a == 169 and b == 254, do: true
  defp special_v4?(a, b, _c) when a == 172 and b >= 16 and b <= 31, do: true
  defp special_v4?(a, b, _c) when a == 192 and b == 168, do: true
  # 192.0.0.0/24 (IETF protocol assignments) and 192.0.2.0/24 (documentation);
  # the rest of 192.0.0.0/16 is public.
  defp special_v4?(a, b, c) when a == 192 and b == 0 and c in [0, 2], do: true
  defp special_v4?(a, b, _c) when a == 198 and b in [18, 19], do: true
  defp special_v4?(a, b, c) when a == 198 and b == 51 and c == 100, do: true
  defp special_v4?(a, b, c) when a == 203 and b == 0 and c == 113, do: true
  defp special_v4?(_a, _b, _c), do: false

  defp v4(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}
end
