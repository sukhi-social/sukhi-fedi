# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.RelationGate do
  @moduledoc """
  フォローしてよいかを決める、ただ一つの場所。

  こちらの人が誰かをフォローするとき（`SukhiFedi.Social.request_follow/2`）も、
  外から Follow が届いたとき（`SukhiFedi.AP.Instructions.Follows`）も、ここで決める。
  答えは三つ:

    * `:refuse`  ── どちらかがどちらかをブロックしている、どちらかが相手のドメインを
      自分でブロックしている、またはサーバーが相手のドメインを止めている（suspend）
    * `:pending` ── 相手が鍵つきで、招待も持っていない。持ち主が許すまで待つ
    * `:accept`  ── それ以外

  `decide/1` は事実だけを見る純粋な関数。事実を集めるのは `facts/3` で、
  読むだけで何も書かない。
  """

  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.Schema.Account

  @type decision :: :accept | :pending | :refuse

  @type facts :: %{
          blocked: boolean(),
          domain_blocked: boolean(),
          locked: boolean(),
          invited: boolean()
        }

  @typedoc """
  フォローする側。こちらに account の行があれば `id` を、無ければ（まだ取り込んで
  いない外の人）`id: nil` と actor の `domain` だけを渡す。行の無い人はブロック
  されようがない（ブロックは行の id に付く）ので、それで足りる。
  """
  @type follower :: %{id: String.t() | nil, domain: String.t() | nil}

  @doc "事実から答えを出す。ブロックは鍵より強い。"
  @spec decide(facts()) :: decision()
  def decide(%{blocked: true}), do: :refuse
  def decide(%{domain_blocked: true}), do: :refuse
  def decide(%{locked: true, invited: false}), do: :pending
  def decide(_), do: :accept

  @doc """
  `follower` が `followee` をフォローしてよいか。`invited?` は FEP-bebd の招待を
  持っているか（外からの Follow だけが持てる）。
  """
  @spec follow(follower() | Account.t(), Account.t(), boolean()) :: decision()
  def follow(follower, %Account{} = followee, invited? \\ false),
    do: follower |> facts(followee, invited?) |> decide()

  @doc "`decide/1` に渡す事実を集める。読むだけ。"
  @spec facts(follower() | Account.t(), Account.t(), boolean()) :: facts()
  def facts(follower, %Account{} = followee, invited?) do
    follower_id = Map.get(follower, :id)
    follower_domain = Map.get(follower, :domain)

    %{
      blocked: blocked_either_way?(follower_id, followee.id),
      domain_blocked:
        own_domain_block?(followee.id, follower_domain) or
          own_domain_block?(follower_id, followee.domain) or
          suspended?(follower_domain) or suspended?(followee.domain),
      locked: followee.locked == true,
      invited: invited? == true
    }
  end

  defp blocked_either_way?(nil, _), do: false

  defp blocked_either_way?(a, b),
    do: Moderation.blocked?(a, b) or Moderation.blocked?(b, a)

  defp own_domain_block?(nil, _), do: false
  defp own_domain_block?(_, nil), do: false
  defp own_domain_block?(account_id, domain), do: Moderation.domain_blocked_by?(account_id, domain)

  defp suspended?(nil), do: false
  defp suspended?(domain), do: Moderation.instance_policy(String.downcase(domain)) == :reject
end
