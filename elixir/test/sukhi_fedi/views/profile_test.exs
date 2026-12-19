# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.ProfileTest do
  use SukhiFedi.ViewsCase
  alias SukhiFedi.Views.Profile

  @alice account(2)

  defp profile!(actor_id, attrs) do
    {:ok, profile} = %{id: actor_id} |> Profile.for_actor(attrs) |> Repo.insert()
    profile
  end

  test "an actor's public face is one record, lists and maps included" do
    fields = [
      %{"name" => "web", "value" => "https://a.test"},
      %{"name" => "pronouns", "value" => "they"}
    ]

    emojis = [%{"shortcode" => "blob", "url" => "https://a.test/b.png"}]

    p =
      profile!(@alice, %{
        display_name: "Alice",
        fields: fields,
        emojis: emojis,
        aliases: ["https://old.test/users/a"],
        public_key_jwk: %{"kty" => "RSA", "n" => "x"},
        birthday: ~D[2000-02-29]
      })

    assert %{
             display_name: "Alice",
             fields: ^fields,
             emojis: ^emojis,
             aliases: ["https://old.test/users/a"],
             public_key_jwk: %{"kty" => "RSA"},
             birthday: ~D[2000-02-29]
           } = Repo.get(Profile, p.id)

    assert {:error, cs} = %{id: @alice} |> Profile.for_actor(%{}) |> Repo.insert()
    assert cs.errors[:account_id]
  end

  test "a group says one of three ways to join" do
    assert {:error, cs} =
             %{id: @alice} |> Profile.for_actor(%{group_openness: "maybe"}) |> Repo.insert()

    assert cs.errors[:group_openness]
    assert profile!(@alice, %{group_openness: "invite_only"}).group_openness == "invite_only"
  end

  test "closing the account erases the profile; the name stays" do
    p = profile!(@alice, %{display_name: "Alice", summary: "hi"})
    {:ok, %{erased: erased}} = Repo.erase_account(@alice)

    assert p.id in erased
    assert Repo.get(Profile, p.id) == nil
    assert %Tombstone{former_type: "actor"} = Repo.get(Tombstone, @alice)
  end
end
