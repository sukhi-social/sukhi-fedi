# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.InboundPackTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Federation.InboundPack

  defp record(body, n) do
    %{
      sha: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower),
      body: body |> :zstd.compress() |> IO.iodata_to_binary(),
      received_at: ~U[2026-12-19 01:02:03Z],
      actor: "https://social.example/users/u#{n}",
      activity_type: "Create",
      activity_id: "https://social.example/act/#{n}",
      http_date: nil,
      digest: nil
    }
  end

  test "a pack is the frames one after another, each readable by its range" do
    records = for n <- 1..5, do: record(String.duplicate("body#{n} ", 50 * n), n)
    %{pack: pack, ranges: ranges, idx: idx, id: id} = InboundPack.build(records)

    assert byte_size(id) == 16

    for r <- records do
      {off, len} = Map.fetch!(ranges, r.sha)
      assert binary_part(pack, off, len) == r.body
    end

    # The whole pack is one zstd stream of the originals.
    whole = pack |> :zstd.decompress() |> IO.iodata_to_binary()
    assert whole == records |> Enum.map(&(&1.body |> :zstd.decompress() |> IO.iodata_to_binary())) |> Enum.join()

    lines = idx |> :zstd.decompress() |> IO.iodata_to_binary() |> String.split("\n", trim: true)
    assert length(lines) == 5
    [sha, off, len | _] = JSON.decode!(hd(lines))
    assert {off, len} == Map.fetch!(ranges, sha)
  end

  test "the id follows the contents, so a retry writes the same key" do
    rs = for n <- 1..3, do: record("x#{n}", n)
    assert InboundPack.build(rs).id == InboundPack.build(rs).id
    refute InboundPack.build(rs).id == InboundPack.build(Enum.take(rs, 2)).id
  end

  test "keys: a packed one carries its range, a loose one is whole" do
    key = InboundPack.pack_key(~U[2026-12-19 01:02:03Z], "0123456789abcdef")
    assert key == "inbound/2026/12/19/pack-0123456789abcdef.zst"
    ref = InboundPack.ref(key, 4096, 812)
    assert ref == key <> "#4096+812"
    assert InboundPack.parse_key(ref) == {key, {4096, 812}}
    assert InboundPack.object_path(ref) == key

    loose = "inbound/2025/01/02/abc.json.zst"
    assert InboundPack.parse_key(loose) == {loose, :whole}
    assert InboundPack.parse_key(key <> "#x+y") == {key <> "#x+y", :whole}
  end
end
