# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Legacy.ImportTablesTest do
  use ExUnit.Case, async: true

  alias SukhiFedi.Legacy.Import

  @moduletag :tmp_dir

  defp rows(dir, lines) do
    path = Path.join(dir, "rows.edn")
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    path
  end

  test "a table that has rows and is neither moved nor left is named", %{tmp_dir: dir} do
    path =
      rows(dir, [
        ~S({:accounts/id 1 :accounts/username "a"}),
        ~S({:outbox/id 1 :outbox/status "published"}),
        ~S({:unicorns/id 9 :unicorns/name "x"}),
        ~S({:dragons/id 2 :dragons/name "y"})
      ])

    assert Import.unknown_tables(path) == ~w(dragons unicorns)
  end

  test "moved tables and left tables are known", %{tmp_dir: dir} do
    path =
      rows(dir, [
        ~S({:accounts/id 1 :accounts/username "a"}),
        ~S({:inbound_events/id 5 :inbound_events/body "{}"}),
        ~S({:oban_jobs/id 3 :oban_jobs/state "completed"})
      ])

    assert Import.unknown_tables(path) == []
  end

  # Every table of a6253f7 (v0.4.14), core and addons, as its migrations leave them: each is
  # moved or left with a reason, so a 0.4 server's export is never refused for a table.
  @tables_0_4 ~w(account_deletions account_notes accounts admin_audits announcement_dismissals
                 announcements blocks bookmarks boosts bubble_instances conversation_participants
                 custom_emojis deco_followers deco_notes deco_prefs decos delivery_receipts
                 email_codes feedback_items follow_invites follow_requests follows inbound_events
                 instance_blocks invite_code_uses invite_codes list_accounts lists
                 maintenance_runs map_peers markers media metric_samples monitored_instances
                 mutes nodeinfo_snapshots note_cleanup_ledger note_media note_tags notes
                 notes_drafts notifications oauth_access_tokens oauth_apps
                 oauth_authorization_codes outbound_events outbox peer_capabilities pinned_notes
                 poll_options poll_votes polls preview_cards pull_cursors pull_heads pull_hosts
                 pull_log pull_peer_stats pull_peers pull_pending pull_stats push_subscriptions
                 quote_authorizations reactions relays reports scheduled_statuses sessions tags
                 webauthn_challenges webauthn_credentials oban_jobs)

  test "every table of a 0.4 server is moved or left", %{tmp_dir: dir} do
    path = rows(dir, for(t <- @tables_0_4, do: "{:#{t}/id 1}"))

    assert Import.unknown_tables(path) == []
  end
end
