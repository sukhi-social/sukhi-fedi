# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Visibility do
  @moduledoc """
  「どこまで見せるか」の一覧を、名前で呼べるようにする。

  いままで、この一覧は八箇所に手で書かれていた。しかも二種類あるのに、
  見た目がほとんど同じ:

      ["public", "unlisted", "followers"]   # DM だけ外す
      ["public", "unlisted"]                # 誰にでも見せるものだけ

  どちらの意味なのかは、周りのコードを読まないと分からない。
  そして**書き忘れると、何も起きない** ── クエリは通るし、行も返る。
  ただ、返ってはいけないものが混ざっているだけ。

  実際そうなった。`Accounts.counts_for/1` だけがこの切りかたから漏れて
  いて、プロフィールの投稿数に DM が入っていた。中身は見えないけれど
  「何通送ったか」は誰でも数えられる状態が、ずっと続いていた。
  timelines も lists も self_cleanup も正しかったので、**揃っていない
  ことに誰も気づけなかった**。

  だから名前をつける。`not_direct()` と書いてあれば、書き忘れは
  「一覧が違う」ではなく「関数を呼んでいない」になって、目に入る。

  ## アトムで持つ

  投稿(`Views.Note`)の `visibility` は `:public` `:unlisted` `:followers`
  `:direct` のどれか。保存先(hosigraph)では keyword、Elixir ではアトム、
  JSON と API に出すときだけ文字列になる。

  文字列のままだと、`v == "publc"` のような書きまちがいも、通ったまま
  何も起きない。アトムなら、知らない値は `cast/1` で `nil` になり、
  一覧にない値は changeset で止まる。外から来る文字列(API の引数、
  AP の audience、配送の payload)は、`cast/1` を通してから比べる。
  """

  @values [:public, :unlisted, :followers, :direct]
  @keywords Enum.map(@values, &Atom.to_string/1)

  @typedoc "投稿を見せる範囲。"
  @type t :: :public | :unlisted | :followers | :direct

  @doc """
  DM 以外ぜんぶ。**「その人の投稿」と言えるもの**の範囲。

  フォロワー限定も入る ── 見える人には見える投稿なので、投稿ではある。
  DM は、少ない相手に向けた投稿ではなく、手紙。
  """
  @spec not_direct() :: [t()]
  def not_direct, do: [:public, :unlisted, :followers]

  @doc """
  誰にでも見せるもの。ログインしていない人に出していい範囲。

  `unlisted` が入るのは、あれが「公開だが一覧に載せない」だから ──
  見せない、ではない。
  """
  @spec public_only() :: [t()]
  def public_only, do: [:public, :unlisted]

  @doc "この鯖が受け付ける、ぜんぶ。`Views.Note` の `Ecto.Enum` の値。"
  @spec all() :: [t()]
  def all, do: @values

  @doc """
  `all/0` を文字列で。保存先の keyword の一覧(`hosi_keyword`)と、
  JSON や API に出す形。
  """
  @spec keywords() :: [String.t()]
  def keywords, do: @keywords

  @doc """
  外から来た値を、範囲のアトムにする。アトムはそのまま、文字列は
  同じ名前のアトムに。どちらでもない値は `nil`。

      iex> SukhiFedi.Visibility.cast("followers")
      :followers
      iex> SukhiFedi.Visibility.cast(:direct)
      :direct
      iex> SukhiFedi.Visibility.cast("private")
      nil

  Mastodon の `"private"` を `:followers` と読むのは、投稿を作る所
  (`Notes.Create`)だけ。ここでは知らない値として扱う。
  """
  @spec cast(term()) :: t() | nil
  def cast(v) when v in @values, do: v
  def cast(v) when v in @keywords, do: String.to_existing_atom(v)
  def cast(_), do: nil

  @doc """
  JSON に出す形(配送の payload、API)。アトムを文字列に、`nil` は `nil` のまま
  ── payload の受け手は「範囲が無い」を公開として読むので、空の文字列にしない。

      iex> SukhiFedi.Visibility.dump(:unlisted)
      "unlisted"
      iex> SukhiFedi.Visibility.dump(nil)
      nil
  """
  @spec dump(t() | String.t() | nil) :: String.t() | nil
  def dump(nil), do: nil
  def dump(v) when is_atom(v), do: Atom.to_string(v)
  def dump(v) when is_binary(v), do: v

  @doc "手紙か。アトムでも文字列でも受ける。"
  @spec direct?(term()) :: boolean()
  def direct?(v), do: cast(v) == :direct

  @doc """
  この鯖の中だけに置く投稿か。外へは、作るときも直すときも消すときも
  出さない ── 新しいフォロワーへの backfill にも入れない。

  いままでは `local_only` が配送の payload にしか乗っておらず、作るとき
  だけ止まって、編集・削除・backfill では外へ出ていた。投稿に保存して、
  その四つが全部ここを聞く。

  投稿(`Views.Note` か、同じ鍵を持つ map)を受ける。鍵の無いもの ──
  保存する前に作られた投稿 ── は、外に出るものとして読む。
  """
  @spec local_only?(map() | nil) :: boolean()
  def local_only?(%{local_only: true}), do: true
  def local_only?(_), do: false

  @doc """
  外の鯖に見せてよい投稿か。AP の URL を引かれたとき、outbox や
  replies の一覧、引用の申し出に答えるとき、ここを聞く。

  公開で、かつこの鯖の中だけのものでないこと。いままでは公開かどうか
  だけを見ていたので、`local_only` の投稿も URL を知っている相手には
  渡していた。
  """
  @spec shown_to_peers?(map() | nil) :: boolean()
  def shown_to_peers?(%{visibility: v} = note), do: cast(v) == :public and not local_only?(note)
  def shown_to_peers?(_), do: false
  @typedoc """
  見る人と投稿の間柄。DB を見て決めるのは `Notes.Read`、その間柄で
  見てよいかを決めるのは `shown_to?/2`。

    * `:anonymous` ── ログインしていない人
    * `:author` ── 書いた人
    * `:follower` ── 書いた人を(この鯖から)フォローしていて、許されている人
    * `:recipient` ── 手紙の宛先にいる人
    * `:other` ── ほかの人
  """
  @type relation :: :anonymous | :author | :follower | :recipient | :other

  @doc """
  その間柄の人に、その範囲の投稿を見せてよいか。表を引くだけで、DB も
  設定も見ない。

  いままでは `Notes.Read.visible_to?/2` の `cond` の途中で DB に問い合わせて
  いて、判定と問い合わせが一つの関数に混ざっていた。間柄を先に決めて
  この表を引く形にすると、全部の組を並べて試せる
  (`test/sukhi_fedi/visibility_shown_to_test.exs`)。#223 の
  `sara/fedi/audience.sara` の `visibleTo?` と同じ表。

  書いた人は、範囲が何であっても自分の投稿を見られる(前と同じ)。
  知らない範囲は、ほかの誰にも見せない。
  """
  @spec shown_to?(t() | nil, relation()) :: boolean()
  def shown_to?(v, _relation) when v in [:public, :unlisted], do: true
  def shown_to?(_v, :author), do: true
  def shown_to?(:followers, :follower), do: true
  def shown_to?(:direct, :recipient), do: true
  def shown_to?(_v, _relation), do: false
end
