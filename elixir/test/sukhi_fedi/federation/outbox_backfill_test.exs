# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Federation.OutboxBackfillTest do
  @moduledoc """
  outbox backfill が「何を取り込むか」の入口。取り込みそのものは
  `Mirror`（DB + 相手の fetch）なので、ここでは選別だけを見る。
  """

  use ExUnit.Case, async: true

  alias SukhiFedi.Federation.OutboxBackfill

  @public "https://www.w3.org/ns/activitystreams#Public"

  defp create(visibility) do
    to =
      case visibility do
        :public -> [@public]
        :unlisted -> ["https://example.test/users/a/followers"]
        :followers -> ["https://example.test/users/a/followers"]
        :direct -> ["https://example.test/users/b"]
      end

    cc =
      case visibility do
        :public -> ["https://example.test/users/a/followers"]
        :unlisted -> [@public]
        _ -> []
      end

    %{
      "type" => "Create",
      "actor" => "https://example.test/users/a",
      "object" => %{
        "type" => "Note",
        "id" => "https://example.test/notes/1",
        "to" => to,
        "cc" => cc
      }
    }
  end

  test "公開・unlisted・followers-only の Create(Note) を取り込む" do
    assert OutboxBackfill.mirrorable?(create(:public))
    assert OutboxBackfill.mirrorable?(create(:unlisted))
    # こちらから follow している相手のフォロワー向けは、フォローして
    # いる人が見られない理由が無い。見せる範囲は visibility が保つ。
    assert OutboxBackfill.mirrorable?(create(:followers))
  end

  test "direct（本当の DM）は取り込まない" do
    refute OutboxBackfill.mirrorable?(create(:direct))
  end

  test "Article / Question も Create なら取り込む" do
    for type <- ["Article", "Question"] do
      assert OutboxBackfill.mirrorable?(put_in(create(:public), ["object", "type"], type))
    end
  end

  test "Announce（相手のブースト）や他の型は取り込まない" do
    refute OutboxBackfill.mirrorable?(%{"type" => "Announce", "object" => %{"type" => "Note"}})
    refute OutboxBackfill.mirrorable?(%{"type" => "Create", "object" => %{"type" => "Video"}})
    refute OutboxBackfill.mirrorable?(%{"type" => "Delete"})
    refute OutboxBackfill.mirrorable?(nil)
  end

  defp acct(name, state, extra \\ []) do
    struct(
      %SukhiFedi.Schema.Account{
        username: name,
        domain: "example.org",
        actor_uri: "https://example.org/users/#{name}"
      },
      [backfill_state: state] ++ extra
    )
  end

  describe "progress_of/2(gov の「様子」が読む形)" do
    test "取り終えた相手は数だけ。残りは並びのまま、普通の map で" do
      at = ~U[2026-12-15 10:00:00Z]
      counts = %{done: 1, running: 0, pending: 0, failed: 1, untouched: 1}

      p =
        OutboxBackfill.progress_of(
          [
            acct("hana", "failed", backfill_error: "outbox_unreachable", backfill_attempted_at: at),
            acct("mori", nil),
            acct("sora", "done", backfill_mirrored: 20)
          ],
          counts
        )

      assert p.counts == counts

      assert [
               %{username: "hana", state: "failed", mirrored: 0, attempted_at: ^at, error: "outbox_unreachable"},
               %{username: "mori", state: "untouched", attempted_at: nil, error: nil}
             ] = p.unfinished

      refute Enum.any?(p.unfinished, &is_struct/1)
    end
  end
end
