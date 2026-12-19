# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiShared.UrlGuard do
  @moduledoc """
  SSRF guard for outbound requests whose destination comes from attacker
  controlled data: the `host` of a WebFinger handle, an actor's inbox or
  sharedInbox, an inbox derived from a remote note's `id`, a media URL.

  Without it a hostile actor can point us at `http://169.254.169.254/…`
  (cloud metadata), `http://127.0.0.1:PORT/…` or an internal `10.x` service
  and make this node issue the request for them.

  Only `https` URLs whose host resolves to public addresses pass. A host is
  rejected if *any* address it resolves to is loopback, private, link-local,
  carrier-grade NAT, unspecified or multicast. DNS is resolved here and every
  returned address is checked, so a name that resolves to an internal IP (DNS
  rebinding) is rejected too.

  This is the one copy: the gateway and the delivery node both call it (it
  lives in `shared/`, a path dependency of each). Change a row of the table
  below and add an example to `shared/test/fixtures/url_guard_ips.json`.
  """

  import Bitwise

  @spec safe?(term()) :: boolean()
  def safe?(url) when is_binary(url) do
    cond do
      # Test env only: Bypass stands up an http://localhost server, which a
      # real guard must reject. Never set in dev/prod.
      Application.get_env(:sukhi_shared, :disable_url_guard, false) ->
        true

      true ->
        case URI.parse(url) do
          %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
            public_host?(host)

          _ ->
            false
        end
    end
  end

  def safe?(_), do: false

  @doc """
  True when `host` resolves, and only, to public addresses. `safe?/1` is
  this plus the `https` rule; callers with their own scheme/port policy
  (link previews allow plain http) call this directly so the address
  rules stay in this one file.
  """
  @spec public_host?(String.t()) :: boolean()
  def public_host?(host) when is_binary(host), do: match?({:ok, _}, only_public(host))

  @doc """
  The addresses `host` resolves to, **only if every one is public**.
  `public_host?/1` answers the same question as a boolean; this hands back the
  answer itself so the caller can connect to exactly these addresses and
  nowhere else.

  That is the DNS-rebinding defence. Checking a name and then letting the HTTP
  client resolve it again opens a window in which a hostile resolver answers
  with a public address for the check and `127.0.0.1` for the connection.
  Closing it takes one resolution: check these addresses, then connect to
  them (`SukhiFedi.Fedi.HttpFetch` does).

  With `:disable_url_guard` set (test env only) any resolvable address passes,
  so a fetch can reach a Bypass server on localhost. `public_host?/1` ignores
  that switch, as it always has.
  """
  @spec public_addrs(String.t()) :: {:ok, [:inet.ip_address()]} | :error
  def public_addrs(host) when is_binary(host) do
    if Application.get_env(:sukhi_shared, :disable_url_guard, false) do
      case resolve(host) do
        {:ok, [_ | _]} = ok -> ok
        _ -> :error
      end
    else
      only_public(host)
    end
  end

  defp only_public(host) do
    case resolve(host) do
      {:ok, [_ | _] = addrs} -> if Enum.all?(addrs, &public_ip?/1), do: {:ok, addrs}, else: :error
      _ -> :error
    end
  end

  # One lookup per address family — the only name resolution in the whole
  # fetch path (`HttpFetch` connects to what this returns). The resolver is
  # `:inet.getaddrs/2` unless a test swaps it (`:resolver`, a 2-arity fun):
  # that is how the DNS-rebinding test proves a second, different answer
  # is never asked for.
  defp resolve(host) do
    cl = String.to_charlist(host)
    lookup = Application.get_env(:sukhi_shared, :resolver, &:inet.getaddrs/2)

    case {lookup.(cl, :inet), lookup.(cl, :inet6)} do
      {{:ok, a}, {:ok, b}} -> {:ok, a ++ b}
      {{:ok, a}, _} -> {:ok, a}
      {_, {:ok, b}} -> {:ok, b}
      _ -> :error
    end
  end

  # ── The address table ──────────────────────────────────────────────────
  #
  # Every range that is not public, one row each: a name, a CIDR, and what
  # the row does. `:refuse` refuses the address. `{:inner_v4, shift}` means
  # the IPv6 address carries an IPv4 one (at `ip >>> shift`, 32 bits), and
  # that inner address is judged by the IPv4 rows. Anything no row covers is
  # public.
  #
  # The rows of one family never overlap, so their order says nothing and
  # the row that refused an address is the only one that could have
  # (`shared/test/url_guard_test.exs` checks this). Before the table, `::1`
  # and `::` had rows of their own inside `::/96`, and which name a refusal
  # got depended on the order of the clauses (sara/PLAN.md §1.5 on #223).
  #
  # `sara/fedi/ipguard.sara` (#223) is the same table written in sara;
  # `shared/test/fixtures/url_guard_ips.json` is the set of examples both
  # should answer alike.
  @rows [
    # IPv4
    {"this network", "0.0.0.0/8", :refuse},
    {"private", "10.0.0.0/8", :refuse},
    {"carrier-grade NAT", "100.64.0.0/10", :refuse},
    {"loopback", "127.0.0.0/8", :refuse},
    {"link-local", "169.254.0.0/16", :refuse},
    {"private", "172.16.0.0/12", :refuse},
    # 192.0.0.0/24 (IETF protocol assignments) and 192.0.2.0/24 (TEST-NET-1)
    # only. Refusing 192.0.0.0/16 whole swallowed 192.0.64.0/18, Automattic's
    # (Gravatar, WordPress.com) ordinary public space; a remote avatar there
    # came back 502 from /proxy/avatar (2026-09-22).
    {"IETF protocol assignments", "192.0.0.0/24", :refuse},
    {"documentation (TEST-NET-1)", "192.0.2.0/24", :refuse},
    {"private", "192.168.0.0/16", :refuse},
    {"multicast and reserved", "224.0.0.0/3", :refuse},
    # IPv6
    # The deprecated IPv4-compatible form; `::` and `::1` are inside it.
    {"IPv4-compatible (unspecified, loopback)", "::/96", :refuse},
    {"IPv4-mapped", "::ffff:0:0/96", {:inner_v4, 0}},
    # NAT64 and 6to4 carry an IPv4 address inside the IPv6 one. A host whose
    # AAAA record is `64:ff9b::7f00:1` names 127.0.0.1 through a translator.
    {"NAT64", "64:ff9b::/96", {:inner_v4, 0}},
    {"local-use NAT64", "64:ff9b:1::/48", :refuse},
    {"discard-only", "100::/64", :refuse},
    {"Teredo", "2001::/32", :refuse},
    {"documentation", "2001:db8::/32", :refuse},
    {"6to4", "2002::/16", {:inner_v4, 80}},
    {"unique local", "fc00::/7", :refuse},
    {"link-local", "fe80::/10", :refuse},
    {"multicast", "ff00::/8", :refuse}
  ]

  @table (for {name, cidr, action} <- @rows do
            [addr, len] = String.split(cidr, "/")
            {:ok, ip} = addr |> String.to_charlist() |> :inet.parse_address()
            words = Tuple.to_list(ip)
            {family, width} = if length(words) == 4, do: {:v4, 8}, else: {:v6, 16}
            bits = width * length(words)
            lo = Enum.reduce(words, 0, fn w, acc -> (acc <<< width) ||| w end)
            hi = lo ||| ((1 <<< (bits - String.to_integer(len))) - 1)
            %{name: name, cidr: cidr, family: family, lo: lo, hi: hi, action: action}
          end)

  @doc """
  The table `check_ip/1` reads: every non-public range, with its name, its
  CIDR, its family (`:v4` / `:v6`), its first and last address as integers,
  and its action. For tests (the rows must not overlap) and for anyone
  holding another implementation of the same rules to this one.
  """
  @spec table() :: [map()]
  def table, do: @table

  @doc """
  Whether `ip` (an `:inet` address tuple) is public, and if not, which row
  says so. The only judgement of an address in the guard: `public_host?/1`,
  `public_addrs/1` and `safe?/1` all come through here.

      iex> SukhiShared.UrlGuard.check_ip({1, 1, 1, 1})
      :public
      iex> SukhiShared.UrlGuard.check_ip({10, 0, 0, 1})
      {:refused, "private 10.0.0.0/8"}
      iex> SukhiShared.UrlGuard.check_ip({0x2002, 0x0A00, 1, 0, 0, 0, 0, 0})
      {:refused, "6to4 2002::/16 > private 10.0.0.0/8"}

  Pure: no DNS, no config.
  """
  @spec check_ip(term()) :: :public | {:refused, String.t()}
  def check_ip({_, _, _, _} = ip), do: judge(:v4, to_int(ip, 8))
  def check_ip({_, _, _, _, _, _, _, _} = ip), do: judge(:v6, to_int(ip, 16))
  def check_ip(_), do: {:refused, "not an address"}

  defp public_ip?(ip), do: check_ip(ip) == :public

  defp judge(family, n) do
    case Enum.find(@table, &(&1.family == family and &1.lo <= n and n <= &1.hi)) do
      nil ->
        :public

      %{action: :refuse} = row ->
        {:refused, label(row)}

      %{action: {:inner_v4, shift}} = row ->
        case judge(:v4, (n >>> shift) &&& 0xFFFFFFFF) do
          :public -> :public
          {:refused, inner} -> {:refused, label(row) <> " > " <> inner}
        end
    end
  end

  defp label(%{name: name, cidr: cidr}), do: name <> " " <> cidr

  defp to_int(ip, width),
    do: ip |> Tuple.to_list() |> Enum.reduce(0, fn w, acc -> (acc <<< width) ||| w end)
end
