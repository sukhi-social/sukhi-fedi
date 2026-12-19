# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.RpcGateTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.RpcGate
  alias SukhiFedi.Schema.{Account, MatrixServerKey, OauthApp}

  # Any schema that carries a key, not only Account.
  defmodule Holder do
    use Ecto.Schema

    embedded_schema do
      field :name, :string
      field :private_key_jwk, :map
    end
  end

  @secrets %{
    private_key_jwk: %{"kty" => "RSA", "d" => "private"},
    ed25519_private_key_jwk: %{"kty" => "OKP", "d" => "private"},
    password_hash: "$argon2id$…",
    totp_secret: <<1, 2, 3>>,
    totp_last_used_step: 12_345,
    translate_deepl_key: <<4, 5, 6>>
  }

  defp account(extra \\ %{}) do
    struct(
      Account,
      Map.merge(
        %{id: 7, username: "hinata", public_key_jwk: %{"kty" => "RSA", "n" => "public"}},
        Map.merge(@secrets, extra)
      )
    )
  end

  defp assert_blank(%Account{} = a) do
    for field <- RpcGate.secret_fields(),
        field in Account.__schema__(:fields),
        do: assert(Map.fetch!(a, field) == nil, "#{field} leaked")
  end

  describe "scrub/1" do
    test "blanks every secret field of an account and keeps the rest" do
      scrubbed = RpcGate.scrub(account())

      assert %Account{id: 7, username: "hinata", public_key_jwk: %{"n" => "public"}} = scrubbed
      assert_blank(scrubbed)
    end

    test "finds an account wherever it sits in the result" do
      {:ok, %{account: acct, app: app, scopes: scopes}} =
        RpcGate.scrub({:ok, %{account: account(), app: %OauthApp{id: 1, name: "x"}, scopes: ["read"]}})

      assert_blank(acct)
      assert %OauthApp{id: 1, name: "x"} = app
      assert scopes == ["read"]
    end

    test "a list of accounts, and an account in a tuple in a map" do
      assert [a, b] = RpcGate.scrub([account(), account(%{id: 8})])
      assert_blank(a)
      assert_blank(b)

      %{rows: [{c, 3}]} = RpcGate.scrub(%{rows: [{account(), 3}]})
      assert_blank(c)
    end

    test "any schema with these fields, not only Account" do
      held = RpcGate.scrub(%Holder{name: "board", private_key_jwk: %{"d" => "private"}})

      assert %Holder{name: "board", private_key_jwk: nil} = held
    end

    test "plain maps with a secret key are blanked too, other keys kept" do
      assert RpcGate.scrub(%{private_key_jwk: %{"d" => "x"}, name: "n"}) ==
               %{private_key_jwk: nil, name: "n"}
    end

    test "opaque structs and plain values pass through untouched" do
      now = DateTime.utc_now()
      uri = URI.parse("https://example.test/x")

      assert RpcGate.scrub({:ok, now, uri, MapSet.new([1]), "s", 3, :a, nil}) ==
               {:ok, now, uri, MapSet.new([1]), "s", 3, :a, nil}
    end

    test "a loaded association is walked, an unloaded one is left as it is" do
      note_like = %{account: account(), others: %Ecto.Association.NotLoaded{__field__: :x}}

      %{account: acct, others: others} = RpcGate.scrub(note_like)

      assert_blank(acct)
      assert %Ecto.Association.NotLoaded{__field__: :x} = others
    end
  end

  describe "schema redaction" do
    # RpcGate blanks these on the way out; `redact: true` keeps them out of
    # `inspect/1`, crash reports and logger metadata on the gateway itself.
    # One list, two doors: a field added to `secret_fields/0` that a schema
    # carries must be redacted there too.
    test "every gated secret a schema carries is redact: true" do
      for schema <- [Account, MatrixServerKey],
          field <- RpcGate.secret_fields(),
          field in schema.__schema__(:fields) do
        assert field in schema.__schema__(:redact_fields),
               "#{inspect(schema)}.#{field} is gated by RpcGate but not redact: true"
      end
    end

    test "inspect hides the key, the hash and the TOTP secret" do
      text = inspect(account())

      for secret <- ["private", "$argon2id$", "12345"] do
        refute text =~ secret
      end
    end
  end

  describe "call/3" do
    test "runs the function and scrubs what it returns" do
      assert {:ok, %Account{username: "hinata"} = a} =
               RpcGate.call(__MODULE__, :returns_account, [])

      assert_blank(a)
    end

    test "an exception propagates, as it does on a plain :rpc.call" do
      assert_raise RuntimeError, "boom", fn -> RpcGate.call(__MODULE__, :raises, []) end
    end
  end

  def returns_account, do: {:ok, account()}
  def raises, do: raise("boom")
end
