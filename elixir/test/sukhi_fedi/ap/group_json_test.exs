# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.AP.GroupJsonTest do
  use ExUnit.Case, async: false

  alias SukhiFedi.AP.GroupJson
  alias SukhiFedi.Schema.Account
  alias SukhiFedi.Views.Deco

  @expected_top_keys ~w(
    @context id type url preferredUsername name summary inbox outbox
    followers manuallyApprovesFollowers discoverable indexable
    endpoints publicKey
  )

  setup do
    prev = Application.get_env(:sukhi_fedi, :domain)
    Application.put_env(:sukhi_fedi, :domain, "test.example")
    on_exit(fn -> Application.put_env(:sukhi_fedi, :domain, prev) end)
    :ok
  end

  test "build_group/2 emits the contracted shape" do
    deco = %Deco{
      slug: "hinata",
      name: "ひなた",
      description: "あたたかい板"
    }

    group = GroupJson.build_group(deco, %Account{public_key_pem: "PEM"})

    assert MapSet.new(Map.keys(group)) == MapSet.new(@expected_top_keys)
    assert group["id"] == "https://test.example/users/hinata-deco"
    assert group["type"] == "Group"
    assert group["url"] == "https://test.example/d/hinata"
    assert group["preferredUsername"] == "hinata-deco"
    assert group["name"] == "ひなた"
    assert group["summary"] == "あたたかい板"
    assert group["inbox"] == "https://test.example/users/hinata-deco/inbox"
    assert group["outbox"] == "https://test.example/users/hinata-deco/outbox"
    assert group["followers"] == "https://test.example/users/hinata-deco/followers"
    # 板は誰でも読める・誰でもフォローできる ── ロックしない。
    assert group["manuallyApprovesFollowers"] == false
    assert group["discoverable"] == true
    assert group["indexable"] == true
    assert group["endpoints"] == %{"sharedInbox" => "https://test.example/inbox"}

    assert MapSet.new(Map.keys(group["publicKey"])) ==
             MapSet.new(~w(id owner publicKeyPem))
  end

  test "build_group/2 blanks description and key when unset" do
    group = GroupJson.build_group(%Deco{slug: "empty", name: "からっぽ"}, %Account{})

    assert group["summary"] == ""
    assert group["publicKey"]["publicKeyPem"] == ""
    refute Map.has_key?(group, "assertionMethod")
  end

  test "build_group/2 emits assertionMethod when an Ed25519 key is set" do
    group =
      GroupJson.build_group(
        %Deco{slug: "hinata", name: "ひなた"},
        %Account{ed25519_public_multibase: "z6MkExample"}
      )

    assert group["assertionMethod"] == [
             %{
               "id" => "https://test.example/users/hinata-deco#ed25519-key",
               "type" => "Multikey",
               "controller" => "https://test.example/users/hinata-deco",
               "publicKeyMultibase" => "z6MkExample"
             }
           ]
  end

  test "build_group/2 emits nameMap/summaryMap when i18n is set, omits it when not" do
    bare = GroupJson.build_group(%Deco{slug: "hinata", name: "ひなた", description: "説明"}, %Account{})
    refute Map.has_key?(bare, "nameMap")
    refute Map.has_key?(bare, "summaryMap")

    translated =
      GroupJson.build_group(%Deco{
        slug: "hinata",
        name: "ひなた",
        description: "説明",
        name_i18n: %{"ko" => "해바라기"},
        description_i18n: %{"ko" => "따뜻한 게시판"}
      }, %Account{})

    assert translated["nameMap"] == %{"ja" => "ひなた", "ko" => "해바라기"}
    assert translated["summaryMap"] == %{"ja" => "説明", "ko" => "따뜻한 게시판"}
  end

  test "build_group/2 infers the primary language when the primary field is Korean" do
    # name/description は「書いた人が実際に選んだ言語」がそのまま入る
    # ── ja だけを主言語と決め打ちしない。上乗せに ja が入っていれば、
    # 主フィールドは(消去法で)韓国語だと分かる。
    group =
      GroupJson.build_group(%Deco{
        slug: "hinata",
        name: "해바라기",
        description: "따뜻한 게시판",
        name_i18n: %{"ja" => "ひなた"},
        description_i18n: %{"ja" => "説明"}
      }, %Account{})

    assert group["nameMap"] == %{"ja" => "ひなた", "ko" => "해바라기"}
    assert group["summaryMap"] == %{"ja" => "説明", "ko" => "따뜻한 게시판"}
  end

  test "actor_uri/1 and deco_username/1 accept a struct or a slug" do
    assert GroupJson.actor_uri("hinata") == "https://test.example/users/hinata-deco"
    assert GroupJson.actor_uri(%Deco{slug: "hinata"}) == "https://test.example/users/hinata-deco"
    assert GroupJson.deco_username("hinata") == "hinata-deco"
    assert GroupJson.deco_username(%Deco{slug: "hinata"}) == "hinata-deco"
  end
end
