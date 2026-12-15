# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Web.Admin.Gov do
  @moduledoc """
  Where each `/admin` page moved to on gov (web-gov), for the one line at the
  top of every `/admin` page (`docs/GOV_PLAN.ja.md`, step 4).

  gov lives on its own origin. Its address is `GOV_URL`; without it, `gov.`
  in front of the server's own host name (`DOMAIN`, port dropped), which is
  how `docs/JOIN.md` sets it up.

  `/admin/pull_federation` and `/admin/system` have no gov screen on purpose:
  raw numbers stay out of gov (plan §3b, Q1). Their line says where the
  numbers are read instead. `/admin/backfill` (catching up a followed
  account's outbox) has no gov screen yet; its line says so.
  """

  @screens [
    {"/admin/users", "#/accounts"},
    {"/admin/reports", "#/reports"},
    {"/admin/invite_codes", "#/invites"},
    {"/admin/announcements", "#/announcements"},
    {"/admin/instance_blocks", "#/connect/blocks"},
    {"/admin/bubble_instances", "#/connect/bubble"},
    {"/admin/relays", "#/connect/relays"},
    {"/admin/map_peers", "#/connect/map"}
  ]

  @numbers ["/admin/pull_federation", "/admin/system"]

  # Pages whose content gov does not show yet. They need a home on gov
  # before `/admin` closes (step 5).
  @not_yet ["/admin/backfill"]

  @doc "gov's base URL, without a trailing slash."
  @spec url() :: String.t()
  def url do
    case Application.get_env(:sukhi_fedi, :gov_url) do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> "https://gov." <> host(Application.get_env(:sukhi_fedi, :domain) || "localhost")
    end
  end

  defp host(domain), do: domain |> to_string() |> String.split(":") |> hd()

  @doc """
  What the line on an `/admin` page says, for that page's path:
  `{:screen, url}` — the same screen on gov; `{:numbers, url}` — no gov
  screen (raw numbers), `url` is gov's first page; `{:not_yet, url}` — gov
  does not show this yet, `url` is gov's first page.
  """
  @spec moved(String.t()) :: {:screen | :numbers | :not_yet, String.t()}
  def moved(path) do
    base = url() <> "/"

    cond do
      Enum.any?(@numbers, &under?(path, &1)) ->
        {:numbers, base}

      Enum.any?(@not_yet, &under?(path, &1)) ->
        {:not_yet, base}

      hit = Enum.find(@screens, fn {prefix, _} -> under?(path, prefix) end) ->
        {:screen, base <> elem(hit, 1)}

      true ->
        {:screen, base <> "#/today"}
    end
  end

  defp under?(path, prefix) do
    path == prefix or String.starts_with?(path, prefix <> "/") or
      String.starts_with?(path, prefix <> ".")
  end
end
