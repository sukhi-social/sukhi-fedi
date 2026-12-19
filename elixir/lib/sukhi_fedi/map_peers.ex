# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.MapPeers do
  @moduledoc """
  「連合の宇宙図」（公開ページ `/map` の星図）に名前を載せてよい
  インスタンスの allow-list。空のままなら星図には何も載らない＝
  管理人が選んだ星だけが公開される、ホワイトリスト式。

  そのサーバーの記録(`SukhiFedi.Views.Server`)の `on_map`。bubble
  (ご近所タイムライン)の `bubble` とは別の印なので、ご近所に居ても地図に
  載せたくない、はあり得るし、その逆もある。

  載せる・外すは、その行と監査の行(`map_peer_added` / `map_peer_removed`)を
  一つのトランザクションで書く。
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias Ecto.Multi
  alias SukhiFedi.{Audit, Repo, Servers}
  alias SukhiFedi.Views.Note
  alias SukhiFedi.Views.Server

  @spec list() :: [%Server{}]
  def list do
    Repo.all(from(s in Server, where: s.on_map == true, order_by: s.domain))
  end

  @spec domains() :: [String.t()]
  def domains do
    Repo.all(from(s in Server, where: s.on_map == true, order_by: s.domain, select: s.domain))
  end

  @spec add(String.t(), String.t()) :: {:ok, %Server{}} | {:error, term()}
  def add(domain, created_by_id) when is_binary(domain) and is_uuid(created_by_id) do
    domain
    |> Servers.put(%{on_map: true, decided_by_id: created_by_id})
    |> write("map_peer_added", created_by_id)
  end

  @spec remove(String.t(), String.t()) :: {:ok, %Server{}} | {:error, :not_found | term()}
  def remove(domain, by_id) when is_binary(domain) and is_uuid(by_id) do
    case Servers.get(domain) do
      %Server{on_map: true} = server ->
        server
        |> Ecto.Changeset.change(on_map: false, decided_by_id: by_id)
        |> write("map_peer_removed", by_id)

      _ ->
        {:error, :not_found}
    end
  end

  defp write(changeset, action, by_id) do
    Multi.new()
    |> Multi.insert_or_update(:server, changeset)
    |> Audit.add_multi(fn %{server: s} ->
      %{action: action, admin_account_id: by_id, target_domain: s.domain}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{server: s}} -> {:ok, s}
      {:error, _step, reason, _so_far} -> {:error, reason}
    end
  end

  @doc """
  もう連合している host を、通信数（そこから届いて保存された note の数）の
  多い順で返す。admin の「どの星を地図に載せるか」選びの下敷き。
  `query` は domain の部分一致（大文字小文字は見ない）。
  """
  @spec known_hosts(keyword()) :: [%{domain: String.t(), notes: non_neg_integer()}]
  def known_hosts(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    query = Keyword.get(opts, :query)

    base =
      from n in Note,
        where: not is_nil(n.domain),
        group_by: n.domain,
        select: %{domain: n.domain, notes: count(n.id)},
        order_by: [desc: count(n.id), asc: n.domain],
        limit: ^limit

    case query && String.trim(query) do
      q when q in [nil, ""] -> base
      q -> from n in base, where: ilike(n.domain, ^("%" <> escape_like(q) <> "%"))
    end
    |> Repo.all()
  end

  defp escape_like(s) do
    s
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end
end
