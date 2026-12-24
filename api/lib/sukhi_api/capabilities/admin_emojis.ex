# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiApi.Capabilities.AdminEmojis do
  @moduledoc """
  Bulk custom-emoji import for admins — `/api/admin/emojis`, not
  Mastodon-compatible. Same gates as the rest of `/api/admin/*`: an OAuth
  bearer with `admin:write` and `is_admin`, both checked by the router.

      POST /api/admin/emojis
      {"emojis": [{"shortcode": "blobcat", "image_url": "https://…/blobcat.png",
                   "category": "Cats", "aliases": ["neko"],
                   "author": "Volpeon", "license": "Apache-2.0"}, …],
       "dry_run": false}

  It is an upsert keyed by shortcode (a local emoji; `domain` is not
  accepted here): sending an existing shortcode replaces its image, category,
  aliases, author and license, so a pack can be re-sent safely. Items are checked first and
  the valid ones are written in one transaction; an invalid item is reported
  and skipped, not fatal. `dry_run: true` checks and reports without writing.

  The answer is 200 with the outcome of every item, in the order sent:

      {"imported": 2, "failed": 1, "dry_run": false,
       "results": [{"index": 0, "shortcode": "blobcat", "status": "ok"},
                   {"index": 1, "shortcode": "x", "status": "error",
                    "error": "invalid_emoji_attributes"}, …]}

  `GET /api/admin/emojis` (`admin:read`) is this server's emoji, for gov's
  list: `{"items": [...], "categories": [...]}`, each item with
  `shortcode`, `url`, `static_url`, `category`, `aliases`,
  `visible_in_picker` and `created_at`, ordered by category and shortcode.
  Unlike `/api/v1/custom_emojis` it carries no HTTP revalidation headers,
  so gov sees an import on its next read.

  Reading and validating live on the gateway's `SukhiFedi.CustomEmojis`
  (`list_local/1`, `list_categories/0`, `import_many/3`); this module only
  gates, decodes and renders.
  """

  use SukhiApi.Capability, addon: :mastodon_api

  alias SukhiApi.GatewayRpc

  # Mirrors SukhiFedi.CustomEmojis @max_import, for the error message only —
  # the gateway is what enforces it.
  @max_import 2_000

  @impl true
  def routes do
    [
      {:get, "/api/admin/emojis", &list_emojis/1, scope: "admin:read"},
      {:post, "/api/admin/emojis", &import_emojis/1, scope: "admin:write"}
    ]
  end

  def list_emojis(_req) do
    with {:ok, list} when is_list(list) <- GatewayRpc.run(SukhiFedi.CustomEmojis, :list_local, []),
         {:ok, categories} when is_list(categories) <-
           GatewayRpc.run(SukhiFedi.CustomEmojis, :list_categories, []) do
      ok(200, %{items: Enum.map(list, &render_emoji/1), categories: categories})
    else
      other -> rpc_error(other)
    end
  end

  defp render_emoji(%{} = e) do
    %{
      shortcode: e.shortcode,
      url: e.image_url,
      static_url: Map.get(e, :static_url) || e.image_url,
      category: Map.get(e, :category),
      aliases: Map.get(e, :aliases) || [],
      visible_in_picker: Map.get(e, :visible_in_picker, true),
      author: Map.get(e, :author),
      license: Map.get(e, :license),
      created_at: SukhiApi.Views.Timestamp.iso8601(Map.get(e, :registered_at))
    }
  end

  def import_emojis(req) do
    admin = req.assigns.current_account

    with {:ok, items, dry_run?} <- parse(req) do
      case GatewayRpc.run(SukhiFedi.CustomEmojis, :import_many, [items, admin.id, [dry_run: dry_run?]]) do
        {:ok, summary} -> ok(200, render(summary))
        {:error, :empty} -> ok(400, %{error: "emojis_empty"})
        {:error, :too_many} -> ok(413, %{error: "too_many", max: @max_import})
        other -> rpc_error(other)
      end
    else
      {:error, :emojis_required} -> ok(400, %{error: "emojis_required"})
    end
  end

  defp parse(req) do
    case decode_body(req) do
      %{"emojis" => items} = body when is_list(items) -> {:ok, items, body["dry_run"] in [true, "true"]}
      _ -> {:error, :emojis_required}
    end
  end

  defp render(%{} = s) do
    %{
      imported: s.imported,
      failed: s.failed,
      dry_run: s.dry_run,
      results: Enum.map(s.results, &render_result/1)
    }
  end

  defp render_result(%{status: :ok} = r),
    do: %{index: r.index, shortcode: r.shortcode, status: "ok"}

  defp render_result(r),
    do: %{index: r.index, shortcode: r.shortcode, status: "error", error: to_string(r.error)}

  defp rpc_error({:unavailable, why}), do: ok(503, GatewayRpc.unavailable_body(why))

  defp rpc_error(_), do: ok(500, %{error: "internal_error"})

  # JSON only: this endpoint takes a list of objects, which a form cannot carry.
  defp decode_body(req) do
    content_type =
      Enum.find_value(req[:headers] || [], "", fn {k, v} ->
        if String.downcase(to_string(k)) == "content-type", do: to_string(v)
      end)

    with true <- String.contains?(content_type, "application/json"),
         {:ok, %{} = body} <- JSON.decode(req[:body] || "") do
      body
    else
      _ -> %{}
    end
  end

  defp ok(status, body) do
    {:ok,
     %{
       status: status,
       body: JSON.encode!(body),
       headers: [{"content-type", "application/json"}]
     }}
  end
end
