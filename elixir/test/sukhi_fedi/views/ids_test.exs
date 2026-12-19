# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Views.IdsTest do
  use SukhiFedi.ViewsCase
  alias SukhiFedi.Views.{Ids, Records}

  @uuid "01a21aec-c46b-7226-b63c-5ab791b7584a"
  @s1 "s1kon20261127t09z13b24vcf2tpy8vep2a"

  @alice account(2)
  @bob account(3)

  test "s1 is the draft's example, and goes back to the UUID" do
    assert Ids.s1(@uuid, "on") == @s1

    assert {:ok, %{uuid: @uuid, code: "on", unix_ms: ms}} = Ids.decode_s1(@s1)
    assert ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() == ~D[2026-11-27]

    for _ <- 1..200 do
      uuid = Ecto.UUID.generate(version: 7)
      assert {:ok, %{uuid: ^uuid}} = uuid |> Ids.s1("xa") |> Ids.decode_s1()
    end

    assert Ids.decode_s1(String.replace(@s1, "20261127", "20261327")) == :error
    assert Ids.decode_s1(binary_part(@s1, 0, 20) <> "zzzzzzzzzzzzzzz") == :error
  end

  test "forms for people are normalized" do
    assert Ids.normalize("S1KON-20261127-09Z13B-24VCF-2TPY8-VEP2A") == @s1
    assert Ids.normalize("s1kon2O261127T09zl3b24vcf2tpy8vep2a") == @s1
  end

  test "id_at makes a UUIDv7 that says the time" do
    at = ~U[2026-12-04 02:00:00Z]
    id = Ids.id_at(at)

    assert <<_::binary-14, "7", _::binary>> = id
    assert Ids.stored_at(id) == at
  end

  test "every record's id is a UUIDv7, its stored time is the id's, and either form finds it" do
    note = note!(@alice)
    boost = boost!(@bob, note)
    {:ok, reaction} = react(@bob, note, "a")
    follow = follow!(@bob, @alice)

    for {record, code} <- [{note, "on"}, {boost, "xa"}, {reaction, "xl"}, {follow, "xf"}] do
      assert <<_::binary-14, "7", _::binary>> = record.id
      assert record.registered_at == Ids.stored_at(record.id)
      assert Records.resolve(record.id).id == record.id
      assert Records.resolve(Ids.s1(record.id, code)).id == record.id
      assert Records.resolve(String.upcase(Ids.s1(record.id, code))).id == record.id
    end
  end

  test "a remote record's id is ours too; its server's time is kept apart" do
    uri = "https://far.test/notes/1"
    then = ~U[2020-01-01 00:00:00Z]
    note = note!(@alice, domain: "far.test", ap_id: uri, published_at: then)

    assert <<_::binary-14, "7", _::binary>> = note.id
    assert note.published_at == then
    assert DateTime.compare(note.registered_at, then) == :gt
    assert Records.resolve(note.id).ap_id == uri

    # where a note is from is read off its URI, not taken from the caller
    {:ok, local} = insert(%Note{}, &Note.changeset/2, %{account_id: @alice, content: "x", domain: "far.test"})
    assert local.domain == nil
  end

  test "a local record is published when it is stored; backfill is marked" do
    note = note!(@alice)
    assert note.published_at == note.registered_at
    refute note.backfilled

    old = note!(@alice, domain: "far.test", ap_id: "https://far.test/notes/2", backfilled: true)
    assert Repo.get(Note, old.id).backfilled
    assert boost!(@bob, old, backfilled: true).backfilled
  end

  test "an id that names nothing finds nothing" do
    assert Records.resolve(Ecto.UUID.generate(version: 7)) == nil
    assert Records.resolve(Ecto.UUID.generate()) == nil
    assert Records.resolve("s1") == nil
    assert Records.resolve("123") == nil
  end

  test "a deleted note keeps its id and answers as a tombstone" do
    note = note!(@alice)
    {:ok, _} = Repo.delete(note)
    id = note.id

    assert %Tombstone{id: ^id} = Records.resolve(id)
    assert %Tombstone{id: ^id} = Records.resolve(Ids.s1(id, "on"))
  end

  test "a given UUIDv7 is kept; another UUID is refused" do
    assert note!(@alice, id: @uuid).id == @uuid

    attrs = %{account_id: @alice, content: "x", id: Ecto.UUID.generate()}
    assert {:error, changeset} = insert(%Note{}, &Note.changeset/2, attrs)
    assert changeset.errors[:id]
  end

  test "a remote URI is one record" do
    uri = "https://far.test/notes/1"
    note!(@alice, domain: "far.test", ap_id: uri)

    attrs = %{account_id: @alice, content: "again", domain: "far.test", ap_id: uri}
    assert {:error, changeset} = insert(%Note{}, &Note.changeset/2, attrs)
    assert Keyword.keys(changeset.errors) == [:ap_id]
  end

  test "to_uuid: the UUID, its s1 form (grouped or in upper case too); anything else is none" do
    for form <- [@uuid, @s1, String.upcase(@s1), "s1kon-20261127-09z13b-24vcf-2tpy8-vep2a"] do
      assert Ids.to_uuid(form) == @uuid, form
    end

    # a number needs its kind (the table it was counted in) before `legacy_ids` is read
    assert Ids.to_uuids([{"nope", :status}, {"12", nil}, {nil, :note}]) == [nil, nil, nil]
  end
end
