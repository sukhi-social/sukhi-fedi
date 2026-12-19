# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.PushRules do
  @moduledoc """
  A user's push rules (Client-Server API, "Push Rules"): the server's
  default rules, as the spec lists them, and the user's own.

  What is kept for a user is only what they changed, as account data of
  type `m.push_rules` (`SukhiFedi.Matrix.Store.put_account_data/4`):

      %{"rules" => %{"override" => [rule, ...], ...},     # the user's own
        "defaults" => %{".m.rule.message" => %{"enabled" => false}, ...}}

  and `ruleset/2` makes the whole ruleset from it, the defaults filled in
  for the user. So a default the spec changes reaches every user, and the
  client never sees this shape: it sees the ruleset.

  The rules are kept and given to clients, which use them to decide what
  to show; this server does not run them yet (no notification counts, no
  push gateway).

  Every function here is pure: it reads a kept map and gives a new one, or
  an error as `{:error, status, errcode, message}`.
  """

  @kinds ~w(override content room sender underride)

  @typedoc "What `ruleset/2` makes the ruleset from."
  @type kept :: map()
  @type error :: {:error, pos_integer(), String.t(), String.t()}

  @doc "The kinds of rule, highest priority first."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The ruleset (`{"override": [...], "content": [...], ...}`) for `user_id`:
  the user's rules before the defaults of their kind, except the master
  switch, which stays first of all.
  """
  @spec ruleset(String.t(), kept() | nil) :: map()
  def ruleset(user_id, kept) do
    kept = kept || %{}
    changed = kept["defaults"] || %{}

    defaults =
      Map.new(defaults(user_id), fn {kind, rules} ->
        {kind, Enum.map(rules, &Map.merge(&1, Map.get(changed, &1["rule_id"], %{})))}
      end)

    Map.new(@kinds, fn kind ->
      own = get_in(kept, ["rules", kind]) || []

      rules =
        case defaults[kind] do
          [%{"rule_id" => ".m.rule.master"} = master | rest] -> [master | own] ++ rest
          rest -> own ++ rest
        end

      {kind, rules}
    end)
  end

  @doc "One rule of the ruleset, or nil."
  @spec rule(String.t(), kept() | nil, String.t(), String.t()) :: map() | nil
  def rule(user_id, kept, kind, rule_id) do
    user_id |> ruleset(kept) |> Map.get(kind, []) |> Enum.find(&(&1["rule_id"] == rule_id))
  end

  @doc """
  Add the user's rule, or replace it. A new rule goes first of its kind
  unless `before` or `after` names another rule of the user's; a replaced
  one keeps its place unless they do.
  """
  @spec put(kept() | nil, String.t(), String.t(), map(), map()) :: {:ok, kept()} | error()
  def put(kept, kind, rule_id, body, position) do
    kept = kept || %{}

    with :ok <- kind(kind),
         :ok <- own_id(rule_id),
         {:ok, rule} <- new_rule(kind, rule_id, body) do
      own = get_in(kept, ["rules", kind]) || []
      at = Enum.find_index(own, &(&1["rule_id"] == rule_id))
      rest = Enum.reject(own, &(&1["rule_id"] == rule_id))

      with {:ok, index} <- place(rest, position, at) do
        {:ok, put_in(kept, [Access.key("rules", %{}), kind], List.insert_at(rest, index, rule))}
      end
    end
  end

  @doc "Take away the user's rule. The defaults stay; they can be turned off."
  @spec delete(kept() | nil, String.t(), String.t()) :: {:ok, kept()} | error()
  def delete(kept, kind, rule_id) do
    kept = kept || %{}

    with :ok <- kind(kind),
         :ok <- own_id(rule_id) do
      own = get_in(kept, ["rules", kind]) || []

      if Enum.any?(own, &(&1["rule_id"] == rule_id)) do
        {:ok, put_in(kept, ["rules", kind], Enum.reject(own, &(&1["rule_id"] == rule_id)))}
      else
        not_found()
      end
    end
  end

  @doc "Turn a rule on or off (`field` \"enabled\"), or change what it does (\"actions\")."
  @spec set(String.t(), kept() | nil, String.t(), String.t(), String.t(), term()) ::
          {:ok, kept()} | error()
  def set(user_id, kept, kind, rule_id, field, value) do
    kept = kept || %{}

    with :ok <- kind(kind),
         :ok <- field_value(field, value) do
      cond do
        rule(user_id, nil, kind, rule_id) != nil ->
          {:ok, put_in(kept, [Access.key("defaults", %{}), Access.key(rule_id, %{}), field], value)}

        own = Enum.find_index(get_in(kept, ["rules", kind]) || [], &(&1["rule_id"] == rule_id)) ->
          {:ok, update_in(kept, ["rules", kind], &List.update_at(&1, own, fn r -> Map.put(r, field, value) end))}

        true ->
          not_found()
      end
    end
  end

  # ── checks ──────────────────────────────────────────────────────────────

  defp kind(kind) when kind in @kinds, do: :ok
  defp kind(_), do: error(400, "M_INVALID_PARAM", "Unknown kind of push rule")

  defp own_id("." <> _), do: error(400, "M_INVALID_PARAM", "Rule IDs starting with . are the server's")
  defp own_id(""), do: error(400, "M_INVALID_PARAM", "A rule needs an ID")
  defp own_id(_), do: :ok

  defp new_rule(kind, rule_id, body) do
    with {:ok, actions} <- actions(body["actions"]),
         {:ok, rest} <- by_kind(kind, rule_id, body) do
      {:ok, Map.merge(%{"rule_id" => rule_id, "default" => false, "enabled" => true, "actions" => actions}, rest)}
    end
  end

  defp by_kind("content", _id, %{"pattern" => p}) when is_binary(p) and p != "", do: {:ok, %{"pattern" => p}}
  defp by_kind("content", _id, _), do: error(400, "M_MISSING_PARAM", "A content rule needs a pattern")

  defp by_kind(kind, _id, body) when kind in ~w(override underride) do
    case Map.get(body, "conditions", []) do
      cs when is_list(cs) ->
        if Enum.all?(cs, &match?(%{"kind" => k} when is_binary(k), &1)),
          do: {:ok, %{"conditions" => cs}},
          else: error(400, "M_INVALID_PARAM", "Each condition needs a kind")

      _ ->
        error(400, "M_INVALID_PARAM", "conditions must be a list")
    end
  end

  # The ID says what it is about: the room, or the sender.
  defp by_kind("room", "!" <> _, _), do: {:ok, %{}}
  defp by_kind("room", _, _), do: error(400, "M_INVALID_PARAM", "A room rule's ID is a room ID")
  defp by_kind("sender", "@" <> _, _), do: {:ok, %{}}
  defp by_kind("sender", _, _), do: error(400, "M_INVALID_PARAM", "A sender rule's ID is a user ID")

  defp actions(actions) when is_list(actions) do
    if Enum.all?(actions, &action?/1),
      do: {:ok, actions},
      else: error(400, "M_INVALID_PARAM", "Unknown push rule action")
  end

  defp actions(_), do: error(400, "M_MISSING_PARAM", "A rule needs actions")

  # "dont_notify" and "coalesce" are gone from the spec but old clients send
  # them; they mean nothing, as an empty list means nothing.
  defp action?(a) when a in ~w(notify dont_notify coalesce), do: true
  defp action?(%{"set_tweak" => t}) when is_binary(t), do: true
  defp action?(_), do: false

  defp field_value("enabled", v) when is_boolean(v), do: :ok
  defp field_value("enabled", _), do: error(400, "M_INVALID_PARAM", "enabled must be true or false")

  defp field_value("actions", v) do
    with {:ok, _} <- actions(v), do: :ok
  end

  defp place(rest, %{"before" => id}, _at) when is_binary(id), do: index_of(rest, id, 0)
  defp place(rest, %{"after" => id}, _at) when is_binary(id), do: index_of(rest, id, 1)
  defp place(_rest, _position, nil), do: {:ok, 0}
  defp place(_rest, _position, at), do: {:ok, at}

  defp index_of(_rest, "." <> _, _), do: error(400, "M_INVALID_PARAM", "A rule cannot be placed by a server rule")

  defp index_of(rest, id, offset) do
    case Enum.find_index(rest, &(&1["rule_id"] == id)) do
      nil -> error(404, "M_NOT_FOUND", "No rule #{id} to place it by")
      i -> {:ok, i + offset}
    end
  end

  defp not_found, do: error(404, "M_NOT_FOUND", "No such push rule")
  defp error(status, errcode, message), do: {:error, status, errcode, message}

  # ── the server's rules ──────────────────────────────────────────────────

  @sound [%{"set_tweak" => "sound", "value" => "default"}]
  @highlight [%{"set_tweak" => "highlight"}]

  @doc "The server-default rules for `user_id` (Client-Server API, \"Predefined Rules\"), by kind."
  @spec defaults(String.t()) :: map()
  def defaults("@" <> rest = user_id) do
    [localpart | _] = String.split(rest, ":", parts: 2)

    %{
      "override" => [
        default(".m.rule.master", [], [], false),
        default(".m.rule.suppress_notices", [match("content.msgtype", "m.notice")], []),
        default(
          ".m.rule.invite_for_me",
          [match("type", "m.room.member"), match("content.membership", "invite"), match("state_key", user_id)],
          ["notify" | @sound]
        ),
        default(".m.rule.member_event", [match("type", "m.room.member")], []),
        default(
          ".m.rule.is_user_mention",
          [%{"kind" => "event_property_contains", "key" => "content.m\\.mentions.user_ids", "value" => user_id}],
          ["notify" | @sound] ++ @highlight
        ),
        default(".m.rule.contains_display_name", [%{"kind" => "contains_display_name"}], ["notify" | @sound] ++ @highlight),
        default(
          ".m.rule.is_room_mention",
          [
            %{"kind" => "event_property_is", "key" => "content.m\\.mentions.room", "value" => true},
            %{"kind" => "sender_notification_permission", "key" => "room"}
          ],
          ["notify" | @highlight]
        ),
        default(
          ".m.rule.roomnotif",
          [%{"kind" => "sender_notification_permission", "key" => "room"}, match("content.body", "@room")],
          ["notify" | @highlight]
        ),
        default(".m.rule.tombstone", [match("type", "m.room.tombstone"), match("state_key", "")], ["notify" | @highlight]),
        default(".m.rule.reaction", [match("type", "m.reaction")], []),
        default(".m.rule.room.server_acl", [match("type", "m.room.server_acl"), match("state_key", "")], []),
        default(
          ".m.rule.suppress_edits",
          [%{"kind" => "event_property_is", "key" => "content.m\\.relates_to.rel_type", "value" => "m.replace"}],
          []
        )
      ],
      "content" => [
        %{
          "rule_id" => ".m.rule.contains_user_name",
          "default" => true,
          "enabled" => true,
          "pattern" => localpart,
          "actions" => ["notify" | @sound] ++ @highlight
        }
      ],
      "room" => [],
      "sender" => [],
      "underride" => [
        default(".m.rule.call", [match("type", "m.call.invite")], ["notify", %{"set_tweak" => "sound", "value" => "ring"}]),
        default(
          ".m.rule.encrypted_room_one_to_one",
          [%{"kind" => "room_member_count", "is" => "2"}, match("type", "m.room.encrypted")],
          ["notify" | @sound]
        ),
        default(
          ".m.rule.room_one_to_one",
          [%{"kind" => "room_member_count", "is" => "2"}, match("type", "m.room.message")],
          ["notify" | @sound]
        ),
        default(".m.rule.message", [match("type", "m.room.message")], ["notify"]),
        default(".m.rule.encrypted", [match("type", "m.room.encrypted")], ["notify"])
      ]
    }
  end

  defp default(id, conditions, actions, enabled \\ true),
    do: %{"rule_id" => id, "default" => true, "enabled" => enabled, "conditions" => conditions, "actions" => actions}

  defp match(key, pattern), do: %{"kind" => "event_match", "key" => key, "pattern" => pattern}
end
