# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Views.MastodonAccount do
  @moduledoc """
  Render an `Account` (or a hydrated map projection) into Mastodon
  v1 Account JSON shape.

  Two render modes:
    * `render/2` — public Account (no `source` block, no scopes)
    * `render_credential/3` — CredentialAccount returned from
      `/api/v1/accounts/verify_credentials`. Includes `source` and
      Mastodon-specific oauth metadata.

  Counts are passed in separately because they're computed by a
  cached gateway helper and we don't want to recount on every
  render. `nil` counts render as `0`.
  """

  alias SukhiApi.Views.{Id, Timestamp}

  # 1x1 透明 PNG。header(バナー)の既定 ─ バナー無しは見えないままで
  # いい。avatar は @default_avatar_path(やさしいシルエット)を使う。
  @default_image "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="

  # 画像が無い人の avatar の既定。web-next はこの URL を「画像なし」の印に
  # して頭文字 + 淡い色に描き替える ─ web-next/server/avatar.ts と末尾を
  # 揃えること。他クライアントにはこのシルエットがそのまま見える。
  @default_avatar_path "/static/avatar-default.svg"

  # The badge a server admin wears. Mastodon's own owner/admin roles are named
  # "Owner" / "Admin" with no colour of their own; `id` is not a number here so
  # it can never collide with the index ids of the badges an admin hands out.
  @admin_badge %{id: "admin", name: "Admin", color: ""}

  @doc """
  Render a single account.

  `account` may be an `Account` struct or a plain map carrying the
  same keys; this is what comes off `:rpc` since structs survive the
  hop as maps.

  `counts` is `%{followers: int, following: int, statuses: int}` (any
  missing key defaults to 0).
  """
  @spec render(map() | nil, map()) :: map() | nil
  def render(account, counts \\ %{})
  def render(nil, _counts), do: nil

  def render(account, counts) do
    local_domain = SukhiApi.Config.domain!()
    username = account.username
    remote_domain = Map.get(account, :domain)

    # acct は Mastodon の慣習: local は "user"、remote は "user@host"。
    # url / uri は local なら自分のドメインで組み、remote なら
    # upsert 時に保存した canonical actor_uri を返す(無い古い行は
    # local 形式に fallback)。
    acct =
      if remote_domain in [nil, ""],
        do: username,
        else: "#{username}@#{remote_domain}"

    actor_uri =
      Map.get(account, :actor_uri) ||
        "https://#{local_domain}/users/#{username}"

    # `url` は人が開く頁、`uri` は ActivityPub の id。local の人の頁は
    # actor JSON の `"url"` と同じ `/@name`(`/users/…` を開くと JSON が
    # 出る)。remote の頁の場所は保存していないので、actor_uri のまま。
    profile_url =
      if remote_domain in [nil, ""],
        do: "https://#{local_domain}/@#{username}",
        else: actor_uri

    # Mastodon spec は avatar/header を「常に非 null の URL」と決めて
    # おり、Moshidon など Kotlin/Gson 系のクライアントは String non-null
    # で受けるので、null を返すと NPE で即クラッシュする。だから画像の
    # 無い人にも必ず既定 URL を返す:
    #   avatar … /static/avatar-default.svg(やさしいシルエット)。web は
    #            この URL を「画像なし」の印として頭文字 + 淡い色に描き
    #            替える。他クライアントにはシルエットがそのまま見える。
    #   header … バナー無しは何も無くていいので、見えない透明 PNG のまま。
    # リモートアカウントの画像は gateway の /proxy/{avatar,header}/:id に
    # 書き換える ─ 閲覧者の IP を相手サーバへ渡さないため。?v= は元 URL の
    # ハッシュで、actor 更新で画像 URL が変われば CF cache も自然に外れる。
    remote? = remote_domain not in [nil, ""]

    avatar =
      proxy_image(remote?, "avatar", account.id, Map.get(account, :avatar_url)) ||
        "https://#{local_domain}#{@default_avatar_path}"

    header =
      proxy_image(remote?, "header", account.id, Map.get(account, :banner_url)) ||
        @default_image

    %{
      id: Id.encode(account.id),
      username: username,
      acct: acct,
      display_name: Map.get(account, :display_name) || username,
      locked: Map.get(account, :locked, false) || false,
      bot: Map.get(account, :is_bot, false) || false,
      discoverable: Map.get(account, :discoverable, false) || false,
      indexable: Map.get(account, :indexable, false) || false,
      group: Map.get(account, :actor_type) == "Group",
      # Sukhi extensions for a Group actor (Bonfire/FEP-1b12): how joins are
      # opened, whether joins are accepted at all, and whether only moderators
      # may post. Clients that don't know groups ignore them.
      group_openness: Map.get(account, :group_openness),
      group_accepts_joins: Map.get(account, :group_accepts_joins),
      group_posting_restricted_to_mods: Map.get(account, :group_posting_restricted_to_mods),
      created_at: Timestamp.iso8601(Map.get(account, :created_at)),
      note: Map.get(account, :summary) || "",
      url: profile_url,
      uri: actor_uri,
      avatar: avatar,
      avatar_static: avatar,
      header: header,
      header_static: header,
      followers_count: Map.get(counts, :followers, 0),
      following_count: Map.get(counts, :following, 0),
      statuses_count: Map.get(counts, :statuses, 0),
      last_status_at: nil,
      emojis: Map.get(account, :emojis) || [],
      avatar_decorations: avatar_decorations(account, remote?),
      fields: fields(account),
      roles: roles(account),
      # Misskey-style entries; extension keys other clients skip.
      location: Map.get(account, :location),
      birthday: birthday(Map.get(account, :birthday)),
      # Account migration. `moved` is Mastodon's "this account has moved"
      # marker, rendered quietly as a link to the new identity (no number,
      # no banner — the truthful state, nothing more). `null` when not
      # moved. `aliases` is the person's declared "also me" set.
      moved: moved(Map.get(account, :moved_to_uri)),
      aliases: Map.get(account, :aliases) || []
    }
  end

  # Misskey 系の飾り。Mastodon の仕様外の拡張キーで、知らないクライアント
  # は読み飛ばす。リモートの画像は avatar と同じく proxy 経由(閲覧者の IP を
  # 相手に渡さない)。無い人は空配列。
  defp avatar_decorations(account, remote?) do
    case Map.get(account, :avatar_decorations) do
      rows when is_list(rows) ->
        rows
        |> Enum.with_index()
        |> Enum.flat_map(fn
          {%{"url" => url} = row, n} when is_binary(url) ->
            [
              %{
                url: if(remote?, do: SukhiApi.Views.ProxyUrl.decoration(account.id, n, url), else: url),
                angle: row["angle"] || 0.0,
                flip_h: row["flip_h"] == true,
                offset_x: row["offset_x"] || 0.0,
                offset_y: row["offset_y"] || 0.0
              }
            ]

          _ ->
            []
        end)

      _ ->
        []
    end
  end

  # A minimal account-shaped object pointing at the new identity. We don't
  # fetch the target per render (that would be an N+1 on every list); the
  # URI is enough for a client to show "moved to" and link through.
  defp moved(uri) when is_binary(uri) and uri != "" do
    handle = uri |> URI.parse() |> Map.get(:path, "") |> to_string() |> Path.basename()
    host = uri |> URI.parse() |> Map.get(:host)
    acct = if is_binary(host) and host != "", do: "#{handle}@#{host}", else: handle

    %{id: uri, acct: acct, username: handle, display_name: handle, url: uri, uri: uri}
  end

  defp moved(_), do: nil

  # Profile fields → Mastodon `fields`. Stored as `%{"name", "value"}`
  # rows (sanitized on write); `verified_at` is always nil — we don't run
  # rel="me" link verification, so we never claim a row is verified.
  defp fields(account) do
    case Map.get(account, :fields) do
      rows when is_list(rows) ->
        Enum.map(rows, fn row ->
          %{name: Map.get(row, "name", ""), value: Map.get(row, "value", ""), verified_at: nil}
        end)

      _ ->
        []
    end
  end

  defp birthday(%Date{} = d), do: Date.to_iso8601(d)
  defp birthday(_), do: nil

  # Public badges (Mastodon `roles`: id / name / color). Names are stored
  # escaped, so a client may set them as HTML-safe text.
  #
  # A server admin always carries the "Admin" badge, in front of the ones the
  # admin handed out: Mastodon shows its highlighted staff roles the same way,
  # so people can see who runs the place. It is derived here, from `is_admin`,
  # and never stored — so it cannot drift from the flag, and nobody can hand
  # it out or take it away by editing badges. Only a local account can have
  # it: `is_admin` is never read from a remote actor.
  defp roles(account) do
    given =
      case Map.get(account, :roles) do
        rows when is_list(rows) ->
          rows
          |> Enum.with_index()
          |> Enum.map(fn {row, n} ->
            %{id: "#{n}", name: Map.get(row, "name", ""), color: Map.get(row, "color", "")}
          end)

        _ ->
          []
      end

    if admin?(account), do: [@admin_badge | given], else: given
  end

  defp admin?(account) do
    Map.get(account, :is_admin, false) == true and Map.get(account, :domain) in [nil, ""]
  end

  # `source.fields`: the value as typed (Markdown) when we have it, so the edit
  # box reopens what was written. Rows without a source (remote, or written
  # before it existed) fall back to the stored HTML.
  defp source_fields(account) do
    case Map.get(account, :fields) do
      rows when is_list(rows) ->
        Enum.map(rows, fn row ->
          %{
            name: Map.get(row, "name", ""),
            value: Map.get(row, "value_source") || plain(Map.get(row, "value", "")),
            verified_at: nil
          }
        end)

      _ ->
        []
    end
  end

  # Stored HTML → the plain text a person would have typed, near enough for an
  # edit box: <br> back to a newline, tags dropped, entities undone.
  defp plain(html) when is_binary(html) do
    html
    |> String.replace(~r/<br\s*\/?>/i, "\n")
    |> String.replace(~r/<[^>]+>/, "")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
  end

  defp plain(other), do: other

  defp lang_list(csv) when is_binary(csv), do: String.split(csv, ",", trim: true)
  defp lang_list(_), do: []

  defp proxy_image(true, kind, id, url) when is_binary(url) do
    SukhiApi.Views.ProxyUrl.profile_image(kind, id, url)
  end

  defp proxy_image(_remote?, _kind, _id, url), do: url

  @doc """
  Render `verify_credentials`-shaped CredentialAccount: extends a
  public Account with `source`, `role`, and a `scopes` echo.
  """
  @spec render_credential(map(), map(), [String.t()]) :: map()
  def render_credential(account, counts, scopes) do
    base = render(account, counts)

    Map.merge(base, %{
      source: %{
        privacy: "public",
        sensitive: false,
        language: nil,
        # The Markdown as typed when we have it; older bios fall back to
        # the stored HTML (the client strips it for the edit box).
        note: Map.get(account, :summary_source) || Map.get(account, :summary) || "",
        fields: source_fields(account),
        follow_requests_count: 0,
        # sukhi's own: how ambient notifications are paced. nil = never chosen.
        notification_hold_minutes: Map.get(account, :notification_hold_minutes),
        notification_grouping: Map.get(account, :notification_grouping, false) || false,
        # sukhi's own: the home timeline's starting filter ("" = none) and
        # whether a boost row hides whose post it is.
        home_filter: Map.get(account, :home_filter) || "",
        boost_hide_name: Map.get(account, :boost_hide_name, false) || false,
        # sukhi's own: how this person likes posts translated. The lists are the
        # languages they read / are learning; the engine is "libre" (this server's
        # translator) or "deepl" (their own key). The key itself is write-only: only
        # its last four characters come back, so a form can say "a key is set".
        translate_reads: lang_list(Map.get(account, :translate_reads)),
        translate_learns: lang_list(Map.get(account, :translate_learns)),
        translate_engine: Map.get(account, :translate_engine) || "libre",
        # sukhi's own: the page may translate posts by itself as they stay on screen.
        translate_auto: Map.get(account, :translate_auto, false) || false,
        translate_deepl_key_hint: Map.get(account, :translate_deepl_key_hint)
      },
      # Mastodon's seeded ids and names: other sites read them to tell who
      # runs the server. "1" there is the administrator bit.
      role:
        if Map.get(account, :is_admin, false) do
          %{id: "3", name: "Owner", permissions: "1", color: "", highlighted: true}
        else
          %{id: "-99", name: "", permissions: "0", color: "", highlighted: false}
        end,
      scopes: scopes
    })
  end

  @spec render_list([map()], map()) :: [map()]
  def render_list(accounts, counts_by_id \\ %{}) when is_list(accounts) do
    Enum.map(accounts, fn a -> render(a, Map.get(counts_by_id, a.id, %{})) end)
  end
end
