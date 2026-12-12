# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.MastodonModeration do
  @moduledoc """
  User-facing moderation surface.

      POST   /api/v1/accounts/:id/block       write:blocks
      POST   /api/v1/accounts/:id/unblock     write:blocks
      POST   /api/v1/accounts/:id/mute        write:mutes
      POST   /api/v1/accounts/:id/unmute      write:mutes
      GET    /api/v1/blocks                   read:blocks
      GET    /api/v1/mutes                    read:mutes
      POST   /api/v1/reports                  write:reports
      GET    /api/v1/domain_blocks            follow
      POST   /api/v1/domain_blocks            follow
      DELETE /api/v1/domain_blocks            follow

  Backed by `SukhiFedi.Addons.Moderation`. Block/unblock returns the
  refreshed Relationship for parity with Mastodon clients that pipe
  the response straight back into their account model.
  """

  use SukhiApi.Capability, addon: :moderation

  alias SukhiApi.GatewayRpc
  alias SukhiApi.Views.{Id, MastodonAccount, MastodonRelationship, Timestamp}

  @impl true
  def routes do
    [
      {:post, "/api/v1/accounts/:id/block", &block/1, scope: "write:blocks"},
      {:post, "/api/v1/accounts/:id/unblock", &unblock/1, scope: "write:blocks"},
      {:post, "/api/v1/accounts/:id/mute", &mute/1, scope: "write:mutes"},
      {:post, "/api/v1/accounts/:id/unmute", &unmute/1, scope: "write:mutes"},
      {:get, "/api/v1/blocks", &list_blocks/1, scope: "read:blocks"},
      {:get, "/api/v1/mutes", &list_mutes/1, scope: "read:mutes"},
      {:post, "/api/v1/reports", &create_report/1, scope: "write:reports"},
      {:get, "/api/v1/domain_blocks", &list_domain_blocks/1, scope: "follow"},
      {:post, "/api/v1/domain_blocks", &block_domain/1, scope: "follow"},
      {:delete, "/api/v1/domain_blocks", &unblock_domain/1, scope: "follow"}
    ]
  end

  def block(req), do: rel_action(req, :block)
  def unblock(req), do: rel_action(req, :unblock)
  def mute(req), do: rel_action(req, :mute)
  def unmute(req), do: rel_action(req, :unmute)

  defp rel_action(req, op) do
    with_viewer(req, fn v ->
      id = parse_uuid(req[:path_params]["id"])

      if is_nil(id) do
        ok(404, %{error: "not_found"})
      else
        # The inner result may be {:error, changeset} (e.g. already
        # blocked) — the refetched Relationship below reports what
        # actually took effect, so only transport failures are errors.
        case call_op(op, v.id, id) do
          {:unavailable, _} = e ->
            rpc_error(e)

          _answered ->
            rel =
              case GatewayRpc.run(SukhiFedi.Social, :list_relationships, [v, [id]]) do
                {:ok, [r]} -> r
                _ -> %{id: id}
              end

            ok(200, MastodonRelationship.render(rel))
        end
      end
    end)
  end

  defp call_op(:block, viewer_id, target_id),
    do: GatewayRpc.run(SukhiFedi.Addons.Moderation, :block, [viewer_id, target_id])

  defp call_op(:unblock, viewer_id, target_id),
    do: GatewayRpc.run(SukhiFedi.Addons.Moderation, :unblock, [viewer_id, target_id])

  defp call_op(:mute, viewer_id, target_id),
    do: GatewayRpc.run(SukhiFedi.Addons.Moderation, :mute, [viewer_id, target_id])

  defp call_op(:unmute, viewer_id, target_id),
    do: GatewayRpc.run(SukhiFedi.Addons.Moderation, :unmute, [viewer_id, target_id])

  def list_blocks(req), do: list_relationship(req, :list_blocks)
  def list_mutes(req), do: list_relationship(req, :list_mutes)

  defp list_relationship(req, fun) do
    with_viewer(req, fn v ->
      case GatewayRpc.run(SukhiFedi.Addons.Moderation, fun, [v.id]) do
        {:ok, accounts} when is_list(accounts) ->
          ok(200, Enum.map(accounts, &MastodonAccount.render(&1, %{})))

        e ->
          # An empty 200 here would tell the client "you block nobody"
          # while the gateway is merely unreachable.
          rpc_error(e)
      end
    end)
  end

  def create_report(req) do
    with_viewer(req, fn v ->
      body = decode_body(req)
      first_status = body["status_ids"] |> List.wrap() |> List.first()

      case body_ids([{body["account_id"], :account}, {first_status, :note}]) do
        {:ok, [target_id, note_id]} -> file_report(v, target_id, note_id, body["comment"] || "")
        e -> rpc_error(e)
      end
    end)
  end

  defp file_report(_viewer, nil, _note_id, _comment), do: ok(422, %{error: "missing_account_id"})

  defp file_report(viewer, target_id, note_id, comment) do
    attrs = %{account_id: viewer.id, target_id: target_id, note_id: note_id, comment: comment}

    case GatewayRpc.run(SukhiFedi.Addons.Moderation, :create_report, [attrs]) do
      {:ok, report} ->
        ok(200, %{
          id: Id.encode(report.id),
          action_taken: false,
          comment: report.comment || "",
          created_at: Timestamp.iso8601(Map.get(report, :registered_at))
        })

      {:error, _} ->
        ok(422, %{error: "validation_failed"})

      e ->
        rpc_error(e)
    end
  end

  # The router makes the IDs of a path and a cursor UUIDs (`SukhiApi.ApiIds`), not those of a
  # body: a client may still name an account or a status by the number the server gave before
  # UUIDv7. The gateway is asked only when one of them is not a UUID already.
  defp body_ids(named) do
    named = Enum.map(named, fn {v, kind} -> {if(is_binary(v), do: v), kind} end)

    if Enum.all?(named, fn {v, _} -> is_nil(v) or parse_uuid(v) end) do
      {:ok, Enum.map(named, fn {v, _} -> v && parse_uuid(v) end)}
    else
      GatewayRpc.run(SukhiFedi.Views.Ids, :to_uuids, [named])
    end
  end

  # Mastodon's domain blocks are the viewer's own: they hide a host from
  # this one account. They never reach the server-wide instance blocks,
  # which only an admin sets (`SukhiApi.Capabilities.Admin`).

  def list_domain_blocks(req) do
    with_viewer(req, fn v ->
      case GatewayRpc.run(SukhiFedi.Addons.Moderation, :list_domain_blocks, [v.id]) do
        {:ok, domains} when is_list(domains) -> ok(200, domains)
        e -> rpc_error(e)
      end
    end)
  end

  def block_domain(req) do
    with_viewer(req, fn v ->
      case domain_param(req) do
        nil ->
          ok(422, %{error: "missing_domain"})

        d ->
          case GatewayRpc.run(SukhiFedi.Addons.Moderation, :block_domain, [v.id, d]) do
            {:ok, _} -> ok(200, %{})
            {:error, _} -> ok(422, %{error: "block_failed"})
            e -> rpc_error(e)
          end
      end
    end)
  end

  def unblock_domain(req) do
    with_viewer(req, fn v ->
      case domain_param(req) do
        nil ->
          ok(422, %{error: "missing_domain"})

        d ->
          case GatewayRpc.run(SukhiFedi.Addons.Moderation, :unblock_domain, [v.id, d]) do
            {:ok, _} -> ok(200, %{})
            {:error, _} -> ok(422, %{error: "unblock_failed"})
            e -> rpc_error(e)
          end
      end
    end)
  end

  # Mastodon clients send `domain` in the body or, for DELETE, the query.
  defp domain_param(req) do
    from_body = decode_body(req)["domain"]

    from_query =
      case req[:query] do
        q when is_binary(q) and q != "" -> URI.decode_query(q)["domain"]
        _ -> nil
      end

    case from_body || from_query do
      d when is_binary(d) and d != "" -> d
      _ -> nil
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp with_viewer(req, fun) do
    case req[:assigns][:current_account] do
      nil -> ok(403, %{error: "this endpoint requires a user-bound token"})
      %{} = v -> fun.(v)
    end
  end

  defp decode_body(req) do
    case req[:body] do
      nil -> %{}
      "" -> %{}
      body when is_binary(body) ->
        case JSON.decode(body) do
          {:ok, m} when is_map(m) -> m
          _ -> URI.decode_query(body)
        end

      body when is_map(body) ->
        body
    end
  end

  # an account's or a note's id (a note id that is none: the report goes without it)
  defp parse_uuid(id) do
    case SukhiShared.Uuid.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end


  defp rpc_error({:unavailable, why}), do: ok(503, GatewayRpc.unavailable_body(why))

  defp rpc_error(_), do: ok(500, %{error: "internal_error"})

  defp ok(status, body) do
    {:ok,
     %{
       status: status,
       body: JSON.encode!(body),
       headers: [{"content-type", "application/json"}]
     }}
  end
end
