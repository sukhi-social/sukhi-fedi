-- SPDX-License-Identifier: AGPL-3.0-or-later
--
-- Rows for the 0.4 → 1.x rehearsal (.github/workflows/migrate-0.4.yml), on a database that
-- a6253f7 has migrated. test/integration/legacy_rehearsal_test.exs checks what becomes of them.
-- Generated once by hand; keep the ids and values in step with that test.
BEGIN;
-- A remote note is inserted without ap_id and given it after: a6253f7's BEFORE INSERT
-- trigger (notes_remote_id_from_published) would replace the id of a row that has one.
INSERT INTO accounts (id, username, display_name, summary, is_admin, public_key_pem, public_key_jwk, private_key_jwk, emojis, fields, aliases, birthday, totp_secret, created_at) VALUES (1, 'alice', 'ね "こ"\ 
	tab 😺', '<p>hi</p>', true, 'PEM-A', '{"kty":"RSA","n":"a"}', '{"kty":"RSA","d":"a"}', ARRAY['{"shortcode":"blob"}'::jsonb], '[{"name":"site","value":"x"}]', ARRAY['https://old.example/users/alice']::text[], '1969-12-31', '\x733363726574'::bytea, '2026-06-01 00:00:00');
INSERT INTO accounts (id, username, domain, actor_uri, inbox_url, shared_inbox_url, public_key_pem, public_key_id, created_at) VALUES (2, 'bob', 'remote.example', 'https://remote.example/users/bob', 'https://remote.example/users/bob/inbox', 'https://remote.example/inbox', 'PEM-B', 'https://remote.example/users/bob#main-key', '2026-06-01 00:00:00');
INSERT INTO accounts (id, username, created_at) VALUES (3, 'dave', '2026-06-01 00:00:00');
INSERT INTO accounts (id, username, deleted_at, created_at) VALUES (4, 'carol', '2026-06-01 00:00:09', '2026-06-01 00:00:00');
INSERT INTO notes (id, account_id, content, visibility, created_at) VALUES (1000, 1, 'hello ね "こ"\ 
	tab 😺', 'public', '2026-06-01 00:00:01');
INSERT INTO notes (id, account_id, content, visibility, created_at) VALUES (1001, 2, '<p>hi</p>', 'public', '2026-06-01 00:00:02');
UPDATE notes SET ap_id = 'https://remote.example/notes/1' WHERE id = 1001;
INSERT INTO notes (id, account_id, content, visibility, created_at) VALUES (1002, 4, 'closed', 'public', '2026-06-01 00:00:03');
INSERT INTO tags (id, name, created_at) VALUES (9, 'tag', '2026-06-01 00:00:00');
INSERT INTO note_tags (note_id, tag_id) VALUES (1000, 9);
INSERT INTO media (id, account_id, url, type, created_at) VALUES (7, 1, '/m/7.png', 'image', '2026-06-01 00:00:00');
INSERT INTO note_media (note_id, media_id) VALUES (1000, 7);
INSERT INTO polls (id, note_id, multiple, voters_count, created_at) VALUES (3, 1000, false, 1, '2026-06-01 00:00:01');
INSERT INTO poll_options (id, poll_id, title, position, votes_count) VALUES (4, 3, 'x', 0, 1);
INSERT INTO poll_options (id, poll_id, title, position, votes_count) VALUES (5, 3, 'y', 1, 0);
INSERT INTO boosts (id, account_id, note_id, created_at) VALUES (11, 1, 1001, '2026-06-01 00:00:05');
INSERT INTO reactions (id, account_id, note_id, emoji, created_at) VALUES (12, 2, 1000, '👍', '2026-06-01 00:00:00');
INSERT INTO follows (id, follower_uri, followee_id, state, created_at) VALUES (13, 'https://remote.example/users/bob', 1, 'accepted', '2026-06-01 00:00:00');
INSERT INTO notifications (id, account_id, from_account_id, note_id, type, created_at) VALUES (15, 1, 2, 1000, 'favourite', '2026-06-01 00:00:00');
INSERT INTO blocks (id, account_id, target_id, inserted_at, updated_at) VALUES (40, 1, 2, '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO mutes (id, account_id, target_id, expires_at, inserted_at, updated_at) VALUES (41, 1, 3, '2026-06-01 00:01:39', '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO bookmarks (id, account_id, note_id, inserted_at, updated_at) VALUES (42, 1, 1001, '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO pinned_notes (id, account_id, note_id, position, created_at) VALUES (43, 1, 1000, 2, '2026-06-01 00:00:00');
INSERT INTO account_notes (id, author_account_id, target_account_id, comment, inserted_at, updated_at) VALUES (44, 1, 2, 'met at the market', '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO lists (id, account_id, title, replies_policy, exclusive, updated_at, created_at) VALUES (50, 1, 'friends', 'list', true, '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO list_accounts (list_id, account_id) VALUES (50, 2);
INSERT INTO follow_requests (id, followee_id, follower_uri, follow_activity, follower_inbox, created_at) VALUES (51, 1, 'https://remote.example/users/bob', '{"id":"https://remote.example/follows/1","type":"Follow"}', 'https://remote.example/users/bob/inbox', '2026-06-01 00:00:00');
INSERT INTO poll_votes (id, account_id, poll_id, option_id, created_at) VALUES (53, 3, 3, 4, '2026-06-01 00:00:00');
INSERT INTO follow_invites (id, account_id, code, created_at) VALUES (54, 1, 'abc', '2026-06-01 00:00:00');
INSERT INTO instance_blocks (id, domain, severity, reason, created_by_id, inserted_at, updated_at) VALUES (60, 'bad.example', 'suspend', 'spam', 1, '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO bubble_instances (id, domain, created_by_id, inserted_at, updated_at) VALUES (61, 'friend.example', 1, '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO map_peers (id, domain, created_by_id, inserted_at, updated_at) VALUES (62, 'friend.example', 1, '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO monitored_instances (id, domain, actor_id, last_version, software_name, consecutive_failures, inactive, last_polled_at, inserted_at, updated_at) VALUES (63, 'friend.example', 2, '4.3.0', 'mastodon', 1, false, '2026-06-01 00:00:05', '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO relays (id, actor_uri, inbox_uri, state, created_by_id, follow_actor_uri, follow_activity_id, inserted_at, updated_at) VALUES (64, 'https://relay.example/actor', 'https://relay.example/inbox', 'accepted', 1, 'https://localhost:4000/actor', 'https://localhost:4000/activities/follow/ab', '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO reports (id, account_id, target_id, note_id, comment, status, resolved_by_id, resolved_at, inserted_at, updated_at) VALUES (65, 1, 2, 1001, 'rude', 'resolved', 1, '2026-06-01 00:00:01', '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO feedback_items (id, body, account_id, created_at) VALUES (66, 'nice', 3, '2026-06-01 00:00:00');
INSERT INTO quote_authorizations (id, note_id, requester_actor_uri, interacting_object_uri, state, created_at) VALUES (67, 1000, 'https://remote.example/users/bob', 'https://remote.example/notes/9', 'approved', '2026-06-01 00:00:00');
INSERT INTO notes_drafts (id, account_id, text, spoiler, sensitive, visibility, inserted_at, updated_at) VALUES (68, 1, 'half', '', false, 'unlisted', '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO decos (id, slug, name, description, created_by_id, has_actor, public_key_pem, public_key_jwk, private_key_jwk, kind, created_at) VALUES (70, 'cats', 'Cats', 'meow', 1, true, 'PEM-C', '{"kty":"RSA","n":"c"}', '{"kty":"RSA","d":"c"}', 'thread', '2026-06-01 00:00:00');
INSERT INTO decos (id, slug, name, has_actor, created_at) VALUES (71, 'dogs', 'Dogs', false, '2026-06-01 00:00:00');
INSERT INTO deco_notes (id, deco_id, note_id, local_only, created_at) VALUES (72, 70, 1000, false, '2026-06-01 00:00:00');
INSERT INTO deco_followers (id, deco_id, follower_uri, inbox_url, created_at) VALUES (73, 70, 'https://remote.example/users/bob', 'https://remote.example/users/bob/inbox', '2026-06-01 00:00:00');
INSERT INTO deco_prefs (id, account_id, deco_id) VALUES (74, 1, 70);
INSERT INTO announcements (id, content, published, all_day, published_at, updated_at, created_at) VALUES (80, 'hello all', true, false, '2026-06-01 00:00:00', '2026-06-01 00:00:00', '2026-06-01 00:00:00');
INSERT INTO announcement_dismissals (id, announcement_id, account_id, created_at) VALUES (81, 80, 1, '2026-06-01 00:00:00');
INSERT INTO admin_audits (id, action, admin_account_id, target_account_id, reason, metadata, created_at) VALUES (82, 'suspend', 1, 2, 'spam', '{"k":"v"}', '2026-06-01 00:00:00');
INSERT INTO account_deletions (id, account_id, requested_at, scheduled_for) VALUES (83, 3, '2026-06-01 00:00:00', '2026-06-02 00:00:00');
INSERT INTO outbox (id, aggregate_type, aggregate_id, subject, payload, status, attempts, published_at, inserted_at) VALUES (90, 'note', '1000', 'ap.out', '{}', 'published', 1, '2026-06-01 00:00:00', '2026-06-01 00:00:00');
DO $$
DECLARE t text; s text;
BEGIN
  FOREACH t IN ARRAY ARRAY['account_deletions', 'account_notes', 'accounts', 'admin_audits', 'announcement_dismissals', 'announcements', 'blocks', 'bookmarks', 'boosts', 'bubble_instances', 'deco_followers', 'deco_notes', 'deco_prefs', 'decos', 'feedback_items', 'follow_invites', 'follow_requests', 'follows', 'instance_blocks', 'lists', 'map_peers', 'media', 'monitored_instances', 'mutes', 'notes', 'notes_drafts', 'notifications', 'outbox', 'pinned_notes', 'poll_options', 'poll_votes', 'polls', 'quote_authorizations', 'reactions', 'relays', 'reports', 'tags'] LOOP
    s := pg_get_serial_sequence(t, 'id');
    IF s IS NOT NULL THEN EXECUTE format('SELECT setval(%L, (SELECT max(id) FROM %I))', s, t); END IF;
  END LOOP;
END $$;
COMMIT;
