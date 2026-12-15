# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Integration.BlockImpactTest do
  @moduledoc """
  What blocking a server would cut, read before an admin decides: the
  follows between our people and theirs (pending ones and other servers'
  left out), the reports about their accounts, and the block in place.
  """

  use SukhiFedi.IntegrationCase, async: false

  @moduletag :integration

  alias SukhiFedi.BlockImpact
  alias SukhiFedi.Addons.Moderation
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Follow

  defp local!(name), do: insert_account!(%Account{username: name, display_name: name, summary: ""})

  defp remote!(name, domain) do
    insert_account!(%Account{username: name, display_name: name, summary: "", domain: domain})
  end

  defp uri(%Account{domain: nil, username: u}), do: "https://#{SukhiFedi.Config.domain!()}/users/#{u}"
  defp uri(%Account{actor_uri: uri}), do: uri

  defp follow!(follower, followee, state \\ "accepted") do
    insert_view!(%Follow{follower_uri: uri(follower), followee_id: followee.id, state: state})
  end

  test "a server nobody here knows cuts nothing" do
    assert %{
             domain: "nobody.test",
             known_accounts: 0,
             we_follow: %{follows: 0, people: 0},
             they_follow: %{follows: 0, people: 0},
             reports: %{open: 0, total: 0},
             block: nil
           } = BlockImpact.for_domain(" Nobody.Test ")
  end

  test "follows both ways, counted by our people, and the reports about them" do
    alice = local!("bi_alice")
    bob = local!("bi_bob")
    eve = remote!("eve", "evil.test")
    mal = remote!("mal", "evil.test")
    _quiet = remote!("quiet", "evil.test")
    olga = remote!("olga", "other.test")

    # ours → theirs: alice follows two of them, bob's is still pending
    follow!(alice, eve)
    follow!(alice, mal)
    follow!(bob, eve, "pending")

    # theirs → ours: two of them follow alice, one follows bob; other.test is not counted
    follow!(eve, alice)
    follow!(mal, alice)
    follow!(mal, bob)
    follow!(olga, alice)

    {:ok, _} = Moderation.create_report(%{account_id: alice.id, target_id: eve.id, comment: "spam"})
    {:ok, done} = Moderation.create_report(%{account_id: bob.id, target_id: mal.id})
    {:ok, _} = Moderation.resolve_report(done.id, alice.id)
    {:ok, _} = Moderation.create_report(%{account_id: alice.id, target_id: olga.id})

    assert %{
             domain: "evil.test",
             known_accounts: 3,
             we_follow: %{follows: 2, people: 1},
             they_follow: %{follows: 3, people: 2},
             reports: %{open: 1, total: 2},
             block: nil
           } = BlockImpact.for_domain("evil.test")
  end

  test "a block already in place is shown with its reason" do
    admin = local!("bi_admin")
    {:ok, _} = Moderation.block_instance("blocked.test", "silence", "spam waves", admin.id)

    assert %{block: %{severity: "silence", reason: "spam waves"}} = BlockImpact.for_domain("blocked.test")
  end
end
