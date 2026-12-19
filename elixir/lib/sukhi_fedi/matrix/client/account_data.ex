# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Matrix.Client.AccountData do
  @moduledoc """
  What a user's clients keep on the server for themselves: account data,
  for the account and per room, and push rules (`SukhiFedi.Matrix.PushRules`),
  which are kept as account data of type `m.push_rules`. Each function
  answers `{status, body}`, as `SukhiFedi.Matrix.Client`'s do.

  Account data is the user's own: it is read and written only by the user
  it belongs to, which is checked here, once, for every endpoint. A write
  rings the user's waiting `/sync`s (`SukhiFedi.Matrix.Wake`), so their
  other devices learn of it.

  `m.push_rules` and `m.fully_read` are the server's to write (the spec:
  through the push rule and read marker endpoints), so a client cannot put
  them here.
  """

  alias SukhiFedi.Matrix.{PushRules, Store, Wake}
  alias SukhiFedi.Matrix.Client.Auth

  @type reply :: {pos_integer(), map()}

  @push_rules "m.push_rules"
  @servers ["m.push_rules", "m.fully_read"]

  # ── account data ────────────────────────────────────────────────────────

  @doc "`GET /user/{userId}/account_data/{type}`, and the room's with a room ID."
  @spec get(Auth.t(), String.t(), String.t(), String.t()) :: reply()
  def get(%Auth{} = who, user_id, room_id \\ "", type) do
    with :ok <- own(who, user_id),
         :ok <- room_id(room_id) do
      case {room_id, type} do
        {"", @push_rules} ->
          {200, push_rules(who)}

        _ ->
          case Store.account_data(user_id, room_id, type) do
            nil -> error(404, "M_NOT_FOUND", "No account data of that type")
            row -> {200, row.content}
          end
      end
    end
  end

  @doc "`PUT /user/{userId}/account_data/{type}`, and the room's with a room ID."
  @spec put(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def put(%Auth{} = who, user_id, room_id \\ "", type, content) do
    with :ok <- own(who, user_id),
         :ok <- room_id(room_id),
         :ok <- writable(type) do
      keep(who, room_id, type, content)
    end
  end

  @doc """
  The account data `/sync` gives: the account's and each room's whose
  place in the stream is past `since` (all of it, `since` nil), as events.
  On a first sync the push rules come too, kept or not, since a client
  reads its rules from there. Also the newest place in the stream, or nil.
  """
  @spec for_sync(Auth.t(), String.t() | nil) :: {[map()], %{String.t() => [map()]}, String.t() | nil}
  def for_sync(%Auth{} = who, since) do
    rows = for row <- Store.account_data(who.user_id), since == nil or row.stream > since, do: row
    {global, rooms} = Enum.split_with(rows, &(&1.room_id == ""))

    global = Enum.map(global, &event(who, &1))

    global =
      if since == nil and not Enum.any?(global, &(&1["type"] == @push_rules)),
        do: [%{"type" => @push_rules, "content" => push_rules(who)} | global],
        else: global

    by_room =
      rooms
      |> Enum.group_by(& &1.room_id)
      |> Map.new(fn {room_id, rows} -> {room_id, Enum.map(rows, &event(who, &1))} end)

    newest = rows |> Enum.map(& &1.stream) |> Enum.max(fn -> nil end)
    {global, by_room, newest}
  end

  defp event(who, %{data_type: @push_rules, room_id: ""}), do: %{"type" => @push_rules, "content" => push_rules(who)}
  defp event(_who, row), do: %{"type" => row.data_type, "content" => row.content}

  # ── push rules ──────────────────────────────────────────────────────────

  @doc "`GET /pushrules/`, and `GET /pushrules/global/` (`scope` given)."
  @spec push_rules(Auth.t(), String.t() | nil) :: reply()
  def push_rules(%Auth{} = who, nil), do: {200, push_rules(who)}

  def push_rules(%Auth{} = who, scope) do
    with :ok <- scope(scope), do: {200, push_rules(who)["global"]}
  end

  defp push_rules(who), do: %{"global" => PushRules.ruleset(who.user_id, kept(who))}

  @doc "`GET /pushrules/global/{kind}/{ruleId}`, or one of its fields (`enabled`, `actions`)."
  @spec get_rule(Auth.t(), String.t(), String.t(), String.t(), String.t() | nil) :: reply()
  def get_rule(%Auth{} = who, scope, kind, rule_id, field \\ nil) do
    with :ok <- scope(scope) do
      case PushRules.rule(who.user_id, kept(who), kind, rule_id) do
        nil -> error(404, "M_NOT_FOUND", "No such push rule")
        rule when field == nil -> {200, rule}
        rule -> {200, %{field => rule[field]}}
      end
    end
  end

  @doc "`PUT /pushrules/global/{kind}/{ruleId}`, placed by `before` or `after` in the query."
  @spec put_rule(Auth.t(), String.t(), String.t(), String.t(), map(), map()) :: reply()
  def put_rule(%Auth{} = who, scope, kind, rule_id, body, query) do
    with :ok <- scope(scope), do: change_rules(who, &PushRules.put(&1, kind, rule_id, body, query))
  end

  @doc "`DELETE /pushrules/global/{kind}/{ruleId}`."
  @spec delete_rule(Auth.t(), String.t(), String.t(), String.t()) :: reply()
  def delete_rule(%Auth{} = who, scope, kind, rule_id) do
    with :ok <- scope(scope), do: change_rules(who, &PushRules.delete(&1, kind, rule_id))
  end

  @doc "`PUT /pushrules/global/{kind}/{ruleId}/enabled` and `/actions`."
  @spec set_rule(Auth.t(), String.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def set_rule(%Auth{} = who, scope, kind, rule_id, field, body) do
    with :ok <- scope(scope) do
      change_rules(who, &PushRules.set(who.user_id, &1, kind, rule_id, field, body[field]))
    end
  end

  defp change_rules(who, change) do
    case change.(kept(who)) do
      {:ok, kept} -> keep(who, "", @push_rules, kept)
      {:error, status, errcode, message} -> error(status, errcode, message)
    end
  end

  defp kept(who) do
    case Store.account_data(who.user_id, "", @push_rules) do
      nil -> nil
      row -> row.content
    end
  end

  # ── shared ──────────────────────────────────────────────────────────────

  defp keep(who, room_id, type, content) do
    :ok = Store.put_account_data(who.user_id, room_id, type, content)
    Wake.ring([who.user_id])
    {200, %{}}
  end

  defp own(%Auth{user_id: user_id}, user_id), do: :ok
  defp own(_who, _user_id), do: error(403, "M_FORBIDDEN", "Not your account data")

  defp room_id(""), do: :ok
  defp room_id("!" <> _), do: :ok
  defp room_id(_), do: error(400, "M_INVALID_PARAM", "Not a room ID")

  defp writable(type) when type in @servers,
    do: error(405, "M_BAD_JSON", "#{type} is written through its own endpoint")

  defp writable(""), do: error(400, "M_INVALID_PARAM", "Account data needs a type")
  defp writable(_type), do: :ok

  defp scope("global"), do: :ok
  defp scope(_), do: error(400, "M_INVALID_PARAM", "The only scope is global")

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
