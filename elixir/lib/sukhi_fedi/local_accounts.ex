# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.LocalAccounts do
  @moduledoc """
  Create local accounts (the `domain IS NULL` rows). Reachable from
  the api node as `SukhiApi.GatewayRpc.call(SukhiFedi.LocalAccounts,
  :create, [attrs])` from the `POST /api/v1/accounts` capability.

  The signup transaction:

    1. consume the invite code (only when one is required or given —
       see `SukhiFedi.Config.invite_required?/0`)
    2. mint an Ed25519/RSA keypair (the AP actor's own keys)
    3. insert the account row with `domain: nil` and `password_hash`

  If any step fails the whole transaction rolls back, so a failed
  insert won't leave a half-spent invite. The keypair comes from
  `SukhiFedi.Keys.new_attrs/0`, the one place a local actor's keys are made.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query, only: [from: 2]

  alias SukhiFedi.Accounts
  alias Ecto.Multi
  alias SukhiFedi.{InviteCodes, Keys, Names, OAuth, AccountRepo}
  alias SukhiFedi.Schema.{Account, AdminAudit, OauthApp, Session}

  require Logger

  @type signup_attrs :: %{
          required(:username) => String.t(),
          # Signed proof from `EmailAuth.confirm_signup_code/2` — the
          # mailbox is proven *before* the account exists, so the row
          # is born with `email_verified_at` set and email login works
          # from minute one. That is also what makes the password safe
          # to skip: a passwordless account always has a working door.
          required(:email_proof) => String.t(),
          optional(:password) => String.t() | nil,
          optional(:display_name) => String.t() | nil,
          optional(:invite_code) => String.t(),
          optional(:entry_key) => String.t()
        }

  @spec create(signup_attrs() | map()) ::
          {:ok, Account.t()}
          | {:error, :invite_invalid}
          | {:error, :invite_used}
          | {:error, :invite_expired}
          | {:error, :invite_missing}
          | {:error, :email_proof_invalid}
          | {:error, :password_too_short}
          | {:error, {:validation, map()}}
  def create(attrs) when is_map(attrs) do
    with {:ok, normalized} <- normalize(attrs),
         {:ok, hash} <- maybe_hash_password(normalized.password) do
      account_attrs =
        Map.merge(
          %{
            username: normalized.username,
            display_name: normalized.display_name || normalized.username,
            email: normalized.email,
            password_hash: hash
          },
          Keys.new_attrs()
        )

      changeset =
        %Account{}
        |> Account.changeset_local(account_attrs)
        # put_change, not cast: the signed proof is the only road to a
        # verified-at-birth address.
        |> Ecto.Changeset.put_change(
          :email_verified_at,
          DateTime.utc_now() |> DateTime.truncate(:second)
        )

      Multi.new()
      |> Multi.insert(:account, changeset)
      |> consume_invite(normalized.invite_code)
      |> consume_entry(normalized.entry_key)
      |> AccountRepo.transaction()
      |> case do
        {:ok, %{account: a, invite: invite}} ->
          {:ok, _} = Names.ensure(a)
          follow_inviter(a, invite)
          {:ok, a}

        # No code was given, and none was asked for.
        {:ok, %{account: a}} ->
          {:ok, _} = Names.ensure(a)
          {:ok, a}

        {:error, :account, %Ecto.Changeset{} = cs, _} ->
          {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}

        {:error, :invite, reason, _} ->
          {:error, reason}

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Create a local account with `is_admin: true`, bypassing the
  invite-code requirement.

  This is the bootstrap door for the very first operator: signup needs
  an invite, and `Accounts.set_admin/3` needs an existing admin to drive
  the back-office UI, so neither can mint the first admin. Reachable as a
  release task — see `SukhiFedi.Release.create_admin/3`.

  `is_admin` is forced on with `put_change`, not cast, so an ordinary
  signup can never smuggle it in through `changeset_local`.
  """
  @spec create_admin(String.t(), String.t(), keyword()) ::
          {:ok, Account.t()}
          | {:error, :password_too_short}
          | {:error, {:validation, map()}}
  def create_admin(username, password, opts \\ [])
      when is_binary(username) and is_binary(password) do
    username = username |> String.trim() |> String.downcase()
    display_name = Keyword.get(opts, :display_name) || username

    with {:ok, hash} <- hash_password(password) do
      attrs =
        Map.merge(
          %{
            username: username,
            display_name: display_name,
            email: Keyword.get(opts, :email),
            password_hash: hash
          },
          Keys.new_attrs()
        )

      %Account{}
      |> Account.changeset_local(attrs)
      |> Ecto.Changeset.put_change(:is_admin, true)
      |> AccountRepo.insert()
      |> case do
        {:ok, a} ->
          {:ok, _} = Names.ensure(a)
          {:ok, a}

        {:error, cs} -> {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
      end
    end
  end

  @doc """
  Create a local account whose only door is a bearer token — no
  password, no email, no session. For the hands that write on behalf
  of someone (a study-notes bot, a bridge) rather than for people.

  Admin-only: the caller is recorded in `admin_audits` (`bot_created`).
  The row is born with `is_bot: true` so it shows as a bot everywhere
  the Mastodon `bot` flag is read. The token is minted under an OAuth
  app owned by the bot itself — that app is how `rotate_bot_token/2`
  finds its way back. The plaintext token is returned exactly once.
  """
  @spec create_bot(String.t(), map()) ::
          {:ok, %{account: Account.t(), token: String.t()}}
          | {:error, {:validation, map()}}
          | {:error, term()}
  def create_bot(admin_id, attrs) when is_uuid(admin_id) and is_map(attrs) do
    username =
      (attrs["username"] || attrs[:username] || "") |> String.trim() |> String.downcase()

    display_name = trim_or_nil(attrs["display_name"] || attrs[:display_name]) || username
    changeset =
      %Account{}
      |> Account.changeset_local(
        Map.merge(%{username: username, display_name: display_name}, Keys.new_attrs())
      )
      # put_change, not cast: an ordinary signup can't declare itself a bot.
      |> Ecto.Changeset.put_change(:is_bot, true)

    Multi.new()
    |> Multi.insert(:account, changeset)
    |> Multi.run(:app, fn _repo, %{account: a} ->
      case OAuth.register_app(%{
             name: "bot:#{a.username}",
             redirect_uris: "urn:ietf:wg:oauth:2.0:oob",
             scopes: "read write",
             owner_account_id: a.id
           }) do
        {:ok, %{app: app}} -> {:ok, app}
        {:error, reason} -> {:error, reason}
      end
    end)
    |> Multi.run(:token, fn _repo, %{account: a, app: app} ->
      OAuth.issue_bot_token(app.id, a.id)
    end)
    |> Multi.insert(:audit, fn %{account: a} ->
      AdminAudit.changeset(%{
        action: "bot_created",
        admin_account_id: admin_id,
        target_account_id: a.id
      })
    end)
    |> AccountRepo.transaction()
    |> case do
      {:ok, %{account: a, token: %{access_token: token}}} ->
        {:ok, _} = Names.ensure(a)
        {:ok, %{account: a, token: token}}

      {:error, :account, %Ecto.Changeset{} = cs, _} ->
        {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  @doc """
  Turn a token-only account's key: every live token it holds is revoked
  and one new one minted, in a single transaction, so there is never a
  moment with two keys or none. Audited as `bot_token_rotated`.

  Only accounts made by `create_bot/2` qualify — the monitor's bot
  actors have `is_bot` too, but no app of their own, and answer
  `:not_found` here.
  """
  @spec rotate_bot_token(String.t(), String.t()) ::
          {:ok, %{account: Account.t(), token: String.t()}} | {:error, :not_found | term()}
  def rotate_bot_token(admin_id, bot_id) when is_uuid(admin_id) and is_uuid(bot_id) do
    with %Account{is_bot: true, domain: nil} = bot <- Accounts.get(bot_id),
         %OauthApp{} = app <- bot_app(bot) do
      Multi.new()
      |> Multi.run(:revoked, fn _repo, _ -> {:ok, OAuth.revoke_account_tokens(bot.id)} end)
      |> Multi.run(:token, fn _repo, _ -> OAuth.issue_bot_token(app.id, bot.id) end)
      |> Multi.insert(
        :audit,
        AdminAudit.changeset(%{
          action: "bot_token_rotated",
          admin_account_id: admin_id,
          target_account_id: bot.id
        })
      )
      |> AccountRepo.transaction()
      |> case do
        {:ok, %{token: %{access_token: token}}} -> {:ok, %{account: bot, token: token}}
        {:error, _step, reason, _} -> {:error, reason}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  # A token-only account owns one app per door: `bot:<name>` for the
  # Mastodon key (`create_bot/2`), `bot-matrix:<name>` for a Matrix device
  # (`issue_bot_matrix_token/3`). Find each by its name, never by owner alone.
  defp bot_app(%Account{id: id, username: username}),
    do: AccountRepo.get_by(OauthApp, owner_account_id: id, name: "bot:" <> username)

  # The oldest of that name: nothing in the table keeps the name to one row,
  # and two first calls at once could once make two.
  defp bot_matrix_app(%Account{id: id, username: username}) do
    name = "bot-matrix:" <> username

    AccountRepo.one(
      from a in OauthApp,
        where: a.owner_account_id == ^id and a.name == ^name,
        order_by: [asc: a.id],
        limit: 1
    )
  end

  # Held to the end of the transaction, so keys for one bot are issued one at a
  # time: one `bot-matrix:` app, and one live key for a device.
  defp lock_bot_app(%OauthApp{id: id}),
    do: AccountRepo.one(from a in OauthApp, where: a.id == ^id, lock: "FOR UPDATE")

  @doc """
  Give a token-only account (`create_bot/2`) a key for the Matrix
  Client-Server API: one device, named in the token's scopes
  (`urn:matrix:client:api:*` and `urn:matrix:client:device:<id>`), which is
  what `SukhiFedi.Matrix.Client.Auth` lets in. The account's Mastodon key
  cannot do this: its scopes are `read write`, and a token-only account has
  no consent screen to pass through.

  The key rides on an app of the bot's own, `bot-matrix:<name>`, whose
  ceiling is the Matrix API alone, so the device scope is checked by the
  same predicate as every other grant (`SukhiFedi.OAuth.issue_bot_matrix_token/3`).
  It has no refresh token and no expiry, like the bot's other key.

  `attrs["device_id"]` names the device (10 to 64 unreserved characters);
  without it one is made. Asking again for the same device turns its key:
  the old one is revoked in the same transaction. The device then shows in
  the account's `/devices` like any sign-in. `rotate_bot_token/2` revokes
  every key the account holds, this one too.

  Admin-only; audited as `bot_matrix_token_issued`. Refused while the
  `:matrix` addon is off, and for a name that cannot be a Matrix ID.
  """
  @spec issue_bot_matrix_token(String.t(), String.t(), map()) ::
          {:ok,
           %{account: Account.t(), token: String.t(), device_id: String.t(), user_id: String.t()}}
          | {:error,
             :not_found | :matrix_disabled | :not_a_matrix_name | {:validation, map()} | term()}
  def issue_bot_matrix_token(admin_id, bot_id, attrs)
      when is_uuid(admin_id) and is_uuid(bot_id) and is_map(attrs) do
    with :ok <- matrix_on(),
         %Account{is_bot: true, domain: nil} = bot <- Accounts.get(bot_id),
         %OauthApp{} = base <- bot_app(bot),
         {:ok, user_id} <- bot_matrix_user_id(bot),
         {:ok, device_id} <- bot_device_id(attrs["device_id"] || attrs[:device_id]) do
      Multi.new()
      |> Multi.run(:lock, fn _repo, _ -> {:ok, lock_bot_app(base)} end)
      |> Multi.run(:app, fn _repo, _ ->
        case bot_matrix_app(bot) do
          %OauthApp{} = app ->
            {:ok, app}

          nil ->
            case OAuth.register_app(%{
                   name: "bot-matrix:" <> bot.username,
                   redirect_uris: "urn:ietf:wg:oauth:2.0:oob",
                   scopes: "urn:matrix:client:api:*",
                   owner_account_id: bot.id
                 }) do
              {:ok, %{app: app}} -> {:ok, app}
              {:error, reason} -> {:error, reason}
            end
        end
      end)
      |> Multi.run(:revoked, fn _repo, _ ->
        {:ok, OAuth.revoke_scoped(bot.id, "urn:matrix:client:device:" <> device_id)}
      end)
      |> Multi.run(:token, fn _repo, %{app: app} ->
        OAuth.issue_bot_matrix_token(app.id, bot.id, device_id)
      end)
      |> Multi.insert(:audit, fn %{revoked: revoked} ->
        AdminAudit.changeset(%{
          action: "bot_matrix_token_issued",
          admin_account_id: admin_id,
          target_account_id: bot.id,
          metadata: %{"device_id" => device_id, "replaced" => revoked}
        })
      end)
      |> AccountRepo.transaction()
      |> case do
        {:ok, %{token: %{access_token: token}}} ->
          {:ok, %{account: bot, token: token, device_id: device_id, user_id: user_id}}

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    else
      {:error, _} = e -> e
      _ -> {:error, :not_found}
    end
  end

  defp matrix_on do
    if SukhiFedi.Addon.Registry.enabled?(:matrix), do: :ok, else: {:error, :matrix_disabled}
  end

  defp bot_matrix_user_id(%Account{username: username}) do
    case SukhiFedi.Matrix.user_id(username) do
      nil -> {:error, :not_a_matrix_name}
      user_id -> {:ok, user_id}
    end
  end

  @bot_device_max 64

  # Matrix's own rule for a device named in a scope (10+ unreserved
  # characters, `SukhiFedi.OAuth` checks it again), with a ceiling so a
  # device id stays a name and not a payload.
  defp bot_device_id(nil),
    do: {:ok, "BOT" <> (:crypto.strong_rand_bytes(10) |> Base.encode32(padding: false))}

  defp bot_device_id(id) when is_binary(id) do
    if byte_size(id) <= @bot_device_max and Regex.match?(~r/\A[A-Za-z0-9\-._~]{10,}\z/, id),
      do: {:ok, id},
      else: {:error, {:validation, %{device_id: ["invalid"]}}}
  end

  defp bot_device_id(_), do: {:error, {:validation, %{device_id: ["invalid"]}}}

  @personal_token_max_days 365
  @personal_token_name_max 40

  @doc """
  Mint a named, expiring token for the caller's own account. Adds one;
  never revokes what the account already holds. The name rides on a
  one-token OAuth app (`token:<name>`) owned by the account, so it can
  be told apart later without a schema of its own.

  `attrs` is the untrusted JSON body: `"name"` (1..#{@personal_token_name_max}
  chars) and `"expires_in_days"` (integer, 1..#{@personal_token_max_days}). Both are
  required — there is no never-expires personal token.
  """
  @spec issue_personal_token(String.t(), map()) ::
          {:ok, %{name: String.t(), token: String.t(), expires_in_days: pos_integer()}}
          | {:error, term()}
  def issue_personal_token(account_id, attrs) when is_uuid(account_id) and is_map(attrs) do
    with {:ok, name} <- personal_token_name(trim_or_nil(attrs["name"])),
         {:ok, days} <- personal_token_days(attrs["expires_in_days"]) do
      Multi.new()
      |> Multi.run(:app, fn _repo, _ ->
        case OAuth.register_app(%{
               name: "token:" <> name,
               redirect_uris: "urn:ietf:wg:oauth:2.0:oob",
               scopes: "read write",
               owner_account_id: account_id
             }) do
          {:ok, %{app: app}} -> {:ok, app}
          {:error, reason} -> {:error, reason}
        end
      end)
      |> Multi.run(:token, fn _repo, %{app: app} ->
        OAuth.issue_personal_token(app.id, account_id, days * 86_400)
      end)
      |> AccountRepo.transaction()
      |> case do
        {:ok, %{token: %{access_token: token}}} ->
          {:ok, %{name: name, token: token, expires_in_days: days}}

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    end
  end

  defp personal_token_name(nil), do: {:error, {:validation, %{name: ["blank"]}}}

  defp personal_token_name(name) when is_binary(name) do
    if String.length(name) <= @personal_token_name_max,
      do: {:ok, name},
      else: {:error, {:validation, %{name: ["too_long"]}}}
  end

  defp personal_token_days(days)
       when is_integer(days) and days >= 1 and days <= @personal_token_max_days,
       do: {:ok, days}

  defp personal_token_days(_), do: {:error, {:validation, %{expires_in_days: ["invalid"]}}}

  defp normalize(attrs) do
    get = fn keys ->
      Enum.find_value(keys, fn k -> Map.get(attrs, k) end)
    end

    username = get.(["username", :username]) |> trim_or_nil()
    password = get.(["password", :password])
    invite = get.(["invite_code", :invite_code, "token", :token]) |> trim_or_nil()
    entry = get.(["entry_key", :entry_key]) |> trim_or_nil()
    proof = get.(["email_proof", :email_proof])
    display_name = get.(["display_name", :display_name]) |> trim_or_nil()

    # The email arrives as a signed proof (mailbox already opened),
    # never as a raw address — required regardless of whether a
    # password is set. The password itself is optional/legacy.
    cond do
      is_nil(invite) and is_nil(entry) and SukhiFedi.Config.invite_required?() ->
        {:error, :invite_missing}

      is_nil(username) ->
        {:error, {:validation, %{username: ["を入れてください"]}}}

      true ->
        case SukhiFedi.Auth.EmailAuth.verify_signup_proof(proof) do
          {:ok, email} ->
            {:ok,
             %{
               username: String.downcase(username),
               password: password,
               invite_code: invite,
               entry_key: entry,
               email: email,
               display_name: display_name
             }}

          {:error, :invalid_proof} ->
            {:error, :email_proof_invalid}
        end
    end
  end

  defp trim_or_nil(nil), do: nil

  defp trim_or_nil(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      v -> v
    end
  end

  defp hash_password(p) when is_binary(p) and byte_size(p) >= 8 do
    {:ok, Argon2.hash_pwd_salt(p)}
  end

  defp hash_password(_), do: {:error, :password_too_short}

  # Signup-side: no password at all is fine (passwordless account);
  # a present one must still clear the 8-byte floor.
  defp maybe_hash_password(nil), do: {:ok, nil}
  defp maybe_hash_password(""), do: {:ok, nil}
  defp maybe_hash_password(p), do: hash_password(p)

  @doc """
  Verify a username + password against a local account, returning the
  account on match. Used by the `/login` controller before minting a
  session cookie.
  """
  @spec authenticate(String.t(), String.t()) ::
          {:ok, Account.t()} | {:error, :invalid}
  def authenticate(username, password) when is_binary(username) and is_binary(password) do
    case SukhiFedi.Accounts.by_local_username(String.downcase(username)) do
      %Account{password_hash: hash} = a when is_binary(hash) ->
        if Argon2.verify_pass(password, hash), do: {:ok, a}, else: {:error, :invalid}

      _ ->
        # Run the verifier anyway to keep the timing close to a real hit.
        Argon2.no_user_verify()
        {:error, :invalid}
    end
  end

  def authenticate(_, _), do: {:error, :invalid}

  @doc """
  Verify a password against the account's stored hash, with the dummy
  verify on the miss path so timing stays flat. The single "are you
  really you?" gate for factor-removing settings (TOTP off, passkey
  delete, changing a verified email) — and the inner check of
  `change_password/3`.
  """
  @spec check_password(Account.t(), term()) :: :ok | {:error, :invalid}
  def check_password(%Account{password_hash: hash}, password)
      when is_binary(hash) and is_binary(password) do
    if Argon2.verify_pass(password, hash), do: :ok, else: {:error, :invalid}
  end

  def check_password(_, _) do
    Argon2.no_user_verify()
    {:error, :invalid}
  end

  @doc """
  Change a local account's password.

  Verifies `current` against the stored hash before swapping in a hash
  of `new`. Returns `{:error, :invalid_current}` if the current password
  doesn't match (with a dummy verify to keep timing even on the account
  that has no hash, e.g. a remote row), or `{:error, :password_too_short}`
  if `new` is under 8 bytes — same floor as signup.

  On success every session for the account is revoked in the same
  transaction, so a changed password logs out all devices (including the
  one that made the change) — they have to sign in again with the new
  password.
  """
  @spec change_password(Account.t(), String.t(), String.t()) ::
          {:ok, Account.t()}
          | {:error, :invalid_current}
          | {:error, :password_too_short}
  def change_password(%Account{id: id} = account, current, new)
      when is_binary(current) and is_binary(new) do
    with :ok <- check_password(account, current),
         {:ok, new_hash} <- hash_password(new) do
      Multi.new()
      |> Multi.update(:account, Ecto.Changeset.change(account, %{password_hash: new_hash}))
      |> Multi.delete_all(:sessions, from(s in Session, where: s.account_id == ^id))
      # Also revoke the account's OAuth bearer tokens, so "change
      # password" actually logs out every API client/device — not just
      # cookie sessions. Otherwise a leaked, never-expiring token kept
      # working after a password change.
      |> Multi.update_all(
        :tokens,
        from(t in SukhiFedi.Schema.OauthAccessToken,
          where: t.account_id == ^id and is_nil(t.revoked_at)
        ),
        set: [revoked_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )
      |> AccountRepo.transaction()
      |> case do
        {:ok, %{account: a}} -> {:ok, a}
        {:error, _step, reason, _} -> {:error, reason}
      end
    else
      {:error, :invalid} -> {:error, :invalid_current}
      {:error, :password_too_short} -> {:error, :password_too_short}
    end
  end

  @doc """
  Give a passwordless account its first password. No "current" check —
  there is nothing to check against — but only when the hash really is
  absent: an account *with* a password must go through
  `change_password/3` and prove the old one.

  Adding a factor doesn't lock anyone out (email login keeps working),
  so no session revocation here.
  """
  @spec set_initial_password(Account.t(), String.t()) ::
          {:ok, Account.t()} | {:error, :has_password | :password_too_short}
  def set_initial_password(%Account{password_hash: nil} = account, new) when is_binary(new) do
    with {:ok, hash} <- hash_password(new) do
      account
      |> Ecto.Changeset.change(%{password_hash: hash})
      |> AccountRepo.update()
    end
  end

  def set_initial_password(%Account{}, _new), do: {:error, :has_password}

  @doc """
  Retire the account's password — the "legacy off" switch. Refused
  while the email is unverified: with no password *and* no email door,
  only a passkey (or nobody) could ever get back in. The caller gates
  this behind a fresh re-auth (`SecurityController`); existing
  sessions stay valid — removing a factor compromises nothing they
  hold.
  """
  @spec remove_password(Account.t()) :: {:ok, Account.t()} | {:error, :no_verified_email}
  def remove_password(%Account{email_verified_at: %DateTime{}} = account) do
    # Only the password goes. TOTP stays — it seconds the email door
    # just as it seconded the password one.
    account
    |> Ecto.Changeset.change(%{password_hash: nil})
    |> AccountRepo.update()
  end

  def remove_password(%Account{}), do: {:error, :no_verified_email}

  @session_ttl_days 30

  @typedoc """
  The device behind a login, as resolved from the request at the cookie
  chokepoint (`Web.Auth.SessionCookie.mint/2`). Both fields may be nil
  — a mint outside a request has no fingerprint.
  """
  @type session_context :: %{
          optional(:ip_text) => String.t() | nil,
          optional(:user_agent) => String.t() | nil
        }

  @doc """
  Mint a session row for `account` and return the plaintext token. The
  token is base64url-encoded random bytes; only the SHA-256 hash is
  persisted (same pattern as OAuth access tokens). The caller drops
  the plaintext into a `session_token` cookie.

  The optional `context` carries the device fingerprint (coarse IP +
  user-agent). When it names a device this account has *never* signed
  in from before (`new_device?/2`), a single quiet "a new device signed
  in" mail goes out — a heads-up after the fact, never a gate: the
  session is minted regardless, and the real second factor (TOTP /
  passkey) has already done its job upstream.
  """
  @spec create_session(Account.t() | integer(), session_context()) :: {:ok, String.t()}
  def create_session(account, context \\ %{})

  def create_session(%Account{id: id}, context), do: create_session(id, context)

  def create_session(account_id, context) when is_uuid(account_id) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    hash = :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    expires_at = DateTime.add(now, @session_ttl_days * 24 * 60 * 60, :second)

    ip = context[:ip_text]
    ua = context[:user_agent]

    # Read the prior fingerprints *before* inserting this one, so the
    # device that's signing in now never counts itself as "seen".
    new_device? = new_device?({ip, ua}, prior_fingerprints(account_id))

    {:ok, _} =
      %SukhiFedi.Schema.Session{}
      |> Ecto.Changeset.cast(
        %{
          token_hash: hash,
          expires_at: expires_at,
          account_id: account_id,
          ip_text: ip,
          user_agent: ua,
          last_seen_at: now
        },
        [:token_hash, :expires_at, :account_id, :ip_text, :user_agent, :last_seen_at]
      )
      |> AccountRepo.insert()

    if new_device?, do: notify_new_device(account_id, ip)

    {:ok, token}
  end

  @doc """
  Every live (unexpired) session for `account`, newest first — what the
  security page lists so the owner can see where they're signed in.
  """
  @spec list_sessions(Account.t() | integer()) :: [Session.t()]
  def list_sessions(%Account{id: id}), do: list_sessions(id)

  def list_sessions(account_id) when is_uuid(account_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    from(s in Session,
      where: s.account_id == ^account_id and s.expires_at > ^now,
      order_by: [desc: s.created_at]
    )
    |> AccountRepo.all()
  end

  @doc """
  Revoke one of `account`'s own sessions by id. Scoped to the account,
  so the id alone can't reach across owners. `{:error, :not_found}` when
  no such row belongs to this account.
  """
  @spec revoke_session(Account.t() | integer(), String.t()) :: :ok | {:error, :not_found}
  def revoke_session(%Account{id: id}, session_id), do: revoke_session(id, session_id)

  def revoke_session(account_id, session_id)
      when is_uuid(account_id) and is_uuid(session_id) do
    {count, _} =
      from(s in Session, where: s.id == ^session_id and s.account_id == ^account_id)
      |> AccountRepo.delete_all()

    if count == 0, do: {:error, :not_found}, else: :ok
  end

  @doc """
  Revoke a session by its plaintext cookie token rather than its row id
  — for dropping *one* of several accounts a browser is signed into
  (`Web.Auth.SessionCookie.remove/2`), where the caller only ever has
  the token, never the row's id. A no-op (not an error) when the token
  doesn't resolve to a live session — the cookie is being cleared
  either way.
  """
  @spec revoke_session_by_token(String.t()) :: :ok
  def revoke_session_by_token(token) when is_binary(token) and token != "" do
    hash = :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
    from(s in Session, where: s.token_hash == ^hash) |> AccountRepo.delete_all()
    :ok
  end

  def revoke_session_by_token(_), do: :ok

  @doc """
  Has this account signed in from this `{ip, user_agent}` pair before?

  Pure so the new-device heads-up is decided in one place and unit-
  testable in isolation. A fingerprint with no IP *and* no UA (nothing
  to recognise a device by) is treated as already-known — silence beats
  a false "new device" alarm. Otherwise the device is new exactly when
  no prior session shares this pair.
  """
  @spec new_device?({String.t() | nil, String.t() | nil}, [{String.t() | nil, String.t() | nil}]) ::
          boolean()
  def new_device?({nil, nil}, _prior), do: false
  def new_device?(fingerprint, prior), do: fingerprint not in prior

  defp prior_fingerprints(account_id) do
    from(s in Session, where: s.account_id == ^account_id, select: {s.ip_text, s.user_agent})
    |> AccountRepo.all()
  end

  # One plain mail to the account's own verified address — no push, no
  # in-app badge, no count. Best-effort: a send that fails just means the
  # heads-up didn't go, the login already stands. Skipped silently when
  # there's no verified address to mail (passwordless accounts always
  # have one, but a half-set-up account may not yet).
  defp notify_new_device(account_id, ip) do
    case Accounts.get(account_id) do
      %Account{email_verified_at: %DateTime{}, email: email} = account when is_binary(email) ->
        _ = SukhiFedi.Auth.LoginNotice.deliver(account, ip)
        :ok

      _ ->
        :ok
    end
  end

  # 招待してくれた人を、ひとつだけフォローする。
  #
  # 繋がりのためでもあるけれど、**本体は招待した側への知らせ**のほう。
  # いままで、コードを渡したあと、その人が来たのかどうか分かる道が無かった。
  # follow 通知なら、よその実装のアプリでもそのまま読める(専用の通知型を
  # 作ると、そこだけ誰にも見えなくなる)。
  #
  # 片方向だけ。招待した側が自動でフォローバックすることはしない ──
  # そちらは、その人が選ぶこと。
  #
  # トランザクションの**外**。ここで転んでも、登録そのものは通す。
  # フォロー一本のために、入れた account を巻き戻すほうが重い。
  #
  # `on_behalf_of_id` があればそちらを優先する。管理者が誰かの代理で出した
  # 招待は、繋がるべき相手が発行者ではなく、その「誰か」なので。
  # A code that was handed over is still spent, even when the door is
  # unlatched — that is how the person who invited gets told (below),
  # and how a one-use code stays one-use.
  defp consume_invite(multi, nil), do: multi

  defp consume_invite(multi, code) do
    Multi.run(multi, :invite, fn _repo, %{account: %Account{id: id}} ->
      case InviteCodes.consume(code, id) do
        {:ok, ic} -> {:ok, ic}
        {:error, :invalid} -> {:error, :invite_invalid}
        {:error, :already_used} -> {:error, :invite_used}
        {:error, :expired} -> {:error, :invite_expired}
      end
    end)
  end

  # The key a greeter's welcome mail carried (docs/JOIN.md). Spent in the
  # same transaction as the account, so a sign-up that fails does not use
  # it up, and two sign-ups on one key cannot both get in.
  defp consume_entry(multi, nil), do: multi

  defp consume_entry(multi, key) do
    Multi.run(multi, :entry, fn _repo, _changes ->
      case SukhiFedi.JoinApplications.consume_entry(key) do
        {:ok, app} -> {:ok, app}
        {:error, :invalid} -> {:error, :entry_invalid}
        {:error, :used} -> {:error, :entry_used}
        {:error, :expired} -> {:error, :entry_expired}
      end
    end)
  end

  defp follow_inviter(%Account{} = newcomer, invite) do
    inviter_id = Map.get(invite, :on_behalf_of_id) || Map.get(invite, :issued_by_id)

    if is_uuid(inviter_id) and inviter_id != newcomer.id do
      # 鍵つきの相手なら pending で止まる ── request_follow がその判断を
      # 持っているので、こちらで follow 行を作らない。冪等でもある。
      case SukhiFedi.Social.request_follow(newcomer, inviter_id) do
        {:ok, _} -> :ok
        {:error, reason} -> Logger.info("招待した人をフォローできず (#{inspect(reason)})")
      end
    end

    :ok
  rescue
    error ->
      Logger.warning("招待した人のフォローで転んだ: #{Exception.message(error)}")
      :ok
  end
end
