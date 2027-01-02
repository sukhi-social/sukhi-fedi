# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.OAuth do
  @moduledoc """
  OAuth 2.0 server.

  Tokens are 32 random bytes, base64url-encoded, returned in plaintext to
  the client exactly once at mint time. Only the SHA-256 hash is stored —
  same pattern as `sessions.token_hash` — so a DB read leak does not yield
  usable bearer tokens. Constant-time lookup via the unique index on
  `oauth_access_tokens.token_hash`.

  Reachable from the api plugin node via
  `SukhiApi.GatewayRpc.call(SukhiFedi.OAuth, :fun, [args])`.
  """

  import SukhiShared.Uuid, only: [is_uuid: 1]

  import Ecto.Query

  alias SukhiFedi.Accounts
  alias Ecto.Multi
  alias SukhiFedi.{Outbox, AccountRepo}
  alias SukhiFedi.Schema.{OauthAccessToken, OauthApp, OauthAuthorizationCode}

  # 10-minute lifetime per RFC 6749 §4.1.2
  @code_ttl_seconds 600

  # ── apps ─────────────────────────────────────────────────────────────────

  @doc """
  Register a new OAuth client app. Returns the app plus the plaintext
  `client_secret`. The plaintext is **only** available in this return
  value; the DB stores its SHA-256 hash.

  Emits `sns.outbox.oauth.app_registered` so future audit/moderation
  addons can react.
  """
  @spec register_app(map()) ::
          {:ok, %{app: OauthApp.t(), client_secret: String.t()}}
          | {:error, Ecto.Changeset.t()}
  def register_app(%{} = params) do
    client_id = generate_token()
    client_secret = generate_token()

    attrs = %{
      client_id: client_id,
      client_secret_hash: hash(client_secret),
      name: params[:name] || params["client_name"] || params["name"],
      redirect_uri: params[:redirect_uris] || params["redirect_uris"] || "",
      scopes: normalize_scopes(params[:scopes] || params["scopes"]),
      website: params[:website] || params["website"],
      owner_account_id: params[:owner_account_id]
    }

    with {:ok, app} <- insert_app(attrs), do: {:ok, %{app: app, client_secret: client_secret}}
  end

  @doc """
  Register a public client (RFC 6749 §2.1): an app on the person's own device
  that can keep no secret, such as a Matrix client registering itself
  (RFC 7591, through `SukhiFedi.Matrix.ClientRegistration`, which decides
  what metadata is acceptable). No secret is handed out; the app proves each
  code with PKCE instead (`create_authorization_code/3` insists on it).

  `redirect_uris` is the list the caller has already checked; `scopes` the
  ceiling the app may ask for.
  """
  @spec register_public_app(%{
          name: String.t(),
          redirect_uris: [String.t()],
          scopes: String.t(),
          website: String.t() | nil
        }) :: {:ok, OauthApp.t()} | {:error, term()}
  def register_public_app(%{name: name, redirect_uris: uris, scopes: scopes} = params)
      when is_list(uris) do
    insert_app(%{
      client_id: generate_token(),
      # Nobody is ever given this; it only fills the column. A public app is
      # let in by `authenticate_client/2` on its client_id alone.
      client_secret_hash: hash(generate_token()),
      name: name,
      redirect_uri: Enum.join(uris, " "),
      scopes: normalize_scopes(scopes),
      website: params[:website],
      public_client: true
    })
  end

  defp insert_app(attrs) do
    Multi.new()
    |> Multi.insert(:app, OauthApp.changeset(%OauthApp{}, attrs))
    |> Outbox.enqueue_multi(
      :outbox_event,
      "sns.outbox.oauth.app_registered",
      "oauth_app",
      & &1.app.id,
      fn %{app: app} ->
        %{app_id: app.id, name: app.name, owner_account_id: app.owner_account_id}
      end
    )
    |> AccountRepo.transaction()
    |> case do
      {:ok, %{app: app}} -> {:ok, app}
      {:error, :app, %Ecto.Changeset{} = cs, _} -> {:error, {:validation, SukhiFedi.Changeset.errors(cs)}}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  @spec find_app_by_client_id(String.t()) :: {:ok, OauthApp.t()} | {:error, :not_found}
  def find_app_by_client_id(client_id) when is_binary(client_id) do
    case AccountRepo.get_by(OauthApp, client_id: client_id) do
      nil -> {:error, :not_found}
      app -> {:ok, app}
    end
  end

  @spec verify_app_secret(OauthApp.t(), String.t()) :: :ok | {:error, :invalid_client}
  def verify_app_secret(%OauthApp{client_secret_hash: hash}, client_secret)
      when is_binary(client_secret) do
    if Plug.Crypto.secure_compare(hash, hash(client_secret)) do
      :ok
    else
      {:error, :invalid_client}
    end
  end

  def verify_app_secret(_app, _no_secret), do: {:error, :invalid_client}

  @doc """
  The one check of who is calling the token and revoke endpoints
  (RFC 6749 §2.3). A confidential app shows its secret. A public app has
  none to show, so its client_id is all it sends; one that sends a secret
  anyway is refused rather than ignored, so a confused client finds out.
  """
  @spec authenticate_client(OauthApp.t(), String.t() | nil) :: :ok | {:error, :invalid_client}
  def authenticate_client(%OauthApp{public_client: true}, secret) when secret in [nil, ""], do: :ok
  def authenticate_client(%OauthApp{public_client: true}, _secret), do: {:error, :invalid_client}
  def authenticate_client(%OauthApp{} = app, secret), do: verify_app_secret(app, secret)

  # ── authorization codes ──────────────────────────────────────────────────

  @doc """
  Mint an authorization code for the given app/account/redirect_uri.
  Returns the plaintext code (only here; DB stores its hash). Code expires
  in #{@code_ttl_seconds} seconds.
  """
  @spec create_authorization_code(OauthApp.t(), SukhiFedi.Schema.Account.t(), map()) ::
          {:ok, %{code: String.t(), state: String.t() | nil}}
          | {:error, :invalid_redirect_uri | :invalid_scope | :invalid_request | :admin_required}
  def create_authorization_code(%OauthApp{} = app, %{id: account_id}, %{} = params) do
    redirect_uri = params[:redirect_uri] || params["redirect_uri"]
    scopes = matrix_scopes(normalize_scopes(params[:scopes] || params["scopes"] || app.scopes))
    state = params[:state] || params["state"]

    with :ok <- check_redirect_uri(app, redirect_uri),
         :ok <- check_scope_subset(scopes, app.scopes),
         :ok <- check_admin_scope(scopes, app, account_id),
         {:ok, challenge} <- check_challenge(params),
         # A public app has no secret to prove the code with later: the
         # verifier is all there is, so the challenge cannot be left out.
         :ok <- if(app.public_client and is_nil(challenge), do: {:error, :invalid_request}, else: :ok) do
      code = generate_token()
      expires_at = utc_now() |> DateTime.add(@code_ttl_seconds, :second)

      {:ok, _} =
        %OauthAuthorizationCode{}
        |> OauthAuthorizationCode.changeset(%{
          code_hash: hash(code),
          app_id: app.id,
          account_id: account_id,
          redirect_uri: redirect_uri,
          scopes: scopes,
          expires_at: expires_at,
          code_challenge: challenge
        })
        |> AccountRepo.insert()

      {:ok, %{code: code, state: state}}
    end
  end

  # ── token exchange ───────────────────────────────────────────────────────

  @doc """
  Exchange an authorization code for an access token (RFC 6749 §4.1.3).
  Idempotency: a code can be redeemed exactly once — replay returns
  `{:error, :invalid_grant}`.
  """
  @spec exchange_code_for_token(map()) ::
          {:ok, map()}
          | {:error, :invalid_grant | :invalid_client | :invalid_redirect_uri}
  def exchange_code_for_token(%{} = params) do
    client_id = params[:client_id] || params["client_id"]
    client_secret = params[:client_secret] || params["client_secret"]
    verifier = params[:code_verifier] || params["code_verifier"]
    code = params[:code] || params["code"]
    redirect_uri = params[:redirect_uri] || params["redirect_uri"]

    with {:ok, app} <- find_app_by_client_id(client_id),
         # A code asked with a PKCE challenge is proven by the verifier (a client
         # with no secret, like a static page, cannot hold one). Any other code
         # is proven by the client secret, as before — and a verifier sent for
         # a code that had no challenge is refused (RFC 9700 §2.1.1).
         challenge = challenge_of(code, app.id),
         :ok <- if(challenge, do: :ok, else: verify_secret_and_no_verifier(app, client_secret, verifier)),
         {:ok, code_row} <- claim_code(code, app.id),
         :ok <- if(challenge, do: verify_pkce(verifier, challenge), else: :ok),
         :ok <- check_redirect_uri_equals(redirect_uri, code_row.redirect_uri) do
      mint_token(app.id, code_row.account_id, code_row.scopes, refresh: true)
    end
  end

  defp verify_secret_and_no_verifier(_app, _secret, verifier) when is_binary(verifier),
    do: {:error, :invalid_grant}

  defp verify_secret_and_no_verifier(app, secret, _), do: verify_app_secret(app, secret)

  # The challenge of a live code, or nil (unknown / spent code: `claim_code` then refuses it).
  defp challenge_of(code, app_id) when is_binary(code) do
    case AccountRepo.get_by(OauthAuthorizationCode, code_hash: hash(code), app_id: app_id) do
      %OauthAuthorizationCode{code_challenge: c} when is_binary(c) -> c
      _ -> nil
    end
  end

  defp challenge_of(_, _), do: nil

  # S256: BASE64URL(SHA256(verifier)) == challenge. The verifier is 43..128 of
  # the unreserved characters (RFC 7636 §4.1).
  defp verify_pkce(verifier, challenge) when is_binary(verifier) do
    if Regex.match?(~r/\A[A-Za-z0-9\-._~]{43,128}\z/, verifier) and
         Plug.Crypto.secure_compare(
           :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false),
           challenge
         ) do
      :ok
    else
      {:error, :invalid_grant}
    end
  end

  defp verify_pkce(_, _), do: {:error, :invalid_grant}

  # No challenge is fine (the client then proves itself with its secret). One
  # that is sent must be S256 and well-formed: `plain` gives nothing a leaked
  # URL would not already give away.
  defp check_challenge(params) do
    challenge = params[:code_challenge] || params["code_challenge"]
    method = params[:code_challenge_method] || params["code_challenge_method"]

    cond do
      challenge in [nil, ""] and method in [nil, ""] -> {:ok, nil}
      method == "S256" and is_binary(challenge) and Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, challenge) -> {:ok, challenge}
      true -> {:error, :invalid_request}
    end
  end

  # `admin` / `admin:*` tokens open the operator's doors. A code carrying one is
  # minted only for an admin account, through an app that an admin owns (apps can
  # be registered by anyone, so the app's own say is not enough). This is the one
  # place that is checked: every route behind `admin:*` sees only what is minted here.
  defp check_admin_scope(scopes, %OauthApp{} = app, account_id) do
    if Enum.any?(split_scopes(scopes), &(&1 == "admin" or String.starts_with?(&1, "admin:"))) do
      cond do
        # このアカウントは管理者ではない(人に「権限がありません」と言える理由)。
        not admin?(account_id) -> {:error, :admin_required}
        # app の持ち主が管理者でない(運営の登録の誤り。人の側では直せない)。
        not admin?(app.owner_account_id) -> {:error, :invalid_scope}
        true -> :ok
      end
    else
      :ok
    end
  end

  defp admin?(id) when is_uuid(id) do
    case Accounts.get(id) do
      %{is_admin: true} -> true
      _ -> false
    end
  end

  defp admin?(_), do: false

  @doc """
  Refresh-token grant (RFC 6749 §6). The refresh token rotates: a new
  refresh token is minted and the old one is revoked atomically.
  """
  @spec refresh_token_grant(map()) ::
          {:ok, map()} | {:error, :invalid_grant | :invalid_client}
  def refresh_token_grant(%{} = params) do
    client_id = params[:client_id] || params["client_id"]
    client_secret = params[:client_secret] || params["client_secret"]
    refresh_token = params[:refresh_token] || params["refresh_token"]

    with {:ok, app} <- find_app_by_client_id(client_id),
         :ok <- authenticate_client(app, client_secret),
         {:ok, old} <- find_refresh_token(refresh_token, app.id) do
      _ =
        OauthAccessToken
        |> where([t], t.id == ^old.id)
        |> AccountRepo.update_all(set: [revoked_at: utc_now()])

      mint_token(app.id, old.account_id, old.scopes, refresh: true)
    end
  end

  @doc """
  Client-credentials grant (RFC 6749 §4.4). No end-user; token has
  `account_id IS NULL` and is intended for app-to-server calls
  (e.g. `POST /api/v1/apps/verify_credentials`, public reads).
  """
  @spec client_credentials_grant(String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :invalid_client | :invalid_scope}
  def client_credentials_grant(client_id, client_secret, requested_scopes \\ nil) do
    with {:ok, app} <- find_app_by_client_id(client_id),
         :ok <- verify_app_secret(app, client_secret) do
      scopes = normalize_scopes(requested_scopes || app.scopes)

      with :ok <- check_scope_subset(scopes, app.scopes) do
        mint_token(app.id, nil, scopes, refresh: false)
      end
    else
      # `find_app_by_client_id/1` distinguishes "no row" as `:not_found`,
      # but the OAuth grant API speaks only RFC 6749's `invalid_client`.
      # Same normalization happens upstream in `authorization_code_grant`.
      {:error, :not_found} -> {:error, :invalid_client}
      other -> other
    end
  end

  # ── bearer verification ──────────────────────────────────────────────────

  @doc """
  Verify a bearer token. Returns the bound account (nil for
  client_credentials), the issuing app, and the granted scopes split on
  whitespace. Updates `last_used_at` opportunistically (best-effort).
  """
  @spec verify_bearer(String.t()) ::
          {:ok, %{account: term(), app: OauthApp.t(), scopes: [String.t()]}}
          | {:error, :invalid_token | :expired | :revoked}
  def verify_bearer(token) when is_binary(token) do
    with {:ok, %{token_id: id} = found} <- peek_bearer(token) do
      touch_token(id)
      {:ok, Map.delete(found, :token_id)}
    end
  end

  @doc """
  `verify_bearer/1` without marking the token as used, for a caller that has
  more to check first. It gives the token's `token_id` for `touch_token/1`.
  """
  @spec peek_bearer(String.t()) ::
          {:ok, %{account: term(), app: OauthApp.t(), scopes: [String.t()], token_id: String.t()}}
          | {:error, :invalid_token | :expired | :revoked}
  def peek_bearer(token) when is_binary(token) do
    h = hash(token)

    case AccountRepo.get_by(OauthAccessToken, token_hash: h) do
      nil ->
        {:error, :invalid_token}

      %OauthAccessToken{revoked_at: %DateTime{}} ->
        {:error, :revoked}

      %OauthAccessToken{expires_at: %DateTime{} = exp} = tok ->
        if DateTime.compare(exp, utc_now()) == :lt do
          {:error, :expired}
        else
          load_token(tok)
        end

      %OauthAccessToken{} = tok ->
        load_token(tok)
    end
  end

  @doc "Mark the token as used now (best effort)."
  @spec touch_token(String.t()) :: :ok
  def touch_token(token_id) do
    OauthAccessToken
    |> where([t], t.id == ^token_id)
    |> AccountRepo.update_all(set: [last_used_at: utc_now()])

    :ok
  end

  # ── revoke ───────────────────────────────────────────────────────────────

  @doc """
  Revoke a token (RFC 7009). Always returns `:ok` — the spec mandates
  idempotent revocation even for unknown tokens, so callers can't probe
  for valid token values.
  """
  @spec revoke_token(map()) :: :ok
  def revoke_token(%{} = params) do
    client_id = params[:client_id] || params["client_id"]
    client_secret = params[:client_secret] || params["client_secret"]
    token = params[:token] || params["token"]

    with {:ok, app} <- find_app_by_client_id(client_id),
         :ok <- authenticate_client(app, client_secret),
         token when is_binary(token) <- token do
      h = hash(token)

      from(t in OauthAccessToken,
        where:
          t.app_id == ^app.id and is_nil(t.revoked_at) and
            (t.token_hash == ^h or t.refresh_token_hash == ^h)
      )
      |> revoke()
    end

    :ok
  end

  @doc """
  Mint an access token for a freshly-signed-up account. Called by the
  `POST /api/v1/accounts` capability after `LocalAccounts.create/1`
  succeeds: the SPA needs a Bearer token immediately so it can drop
  the user into the timeline without a second redirect through
  `/oauth/authorize`.
  """
  @spec issue_initial_token(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def issue_initial_token(app_id, account_id, scopes)
      when is_uuid(app_id) and is_uuid(account_id) and is_binary(scopes) do
    # Enforce the app's scope ceiling here too (the other grants already
    # do), so signup can't mint a token with scopes beyond what the app
    # registered.
    case AccountRepo.get(OauthApp, app_id) do
      nil ->
        {:error, :invalid_client}

      %OauthApp{} = app ->
        with :ok <- check_scope_subset(scopes, app.scopes) do
          mint_token(app_id, account_id, scopes, refresh: true)
        end
    end
  end

  @doc """
  Mint the one key of a token-only account (`LocalAccounts.create_bot/2`).

  No refresh token and no expiry: the account has no password, no
  email and no session, so an expired token would lock it out for
  good with nobody to notice. The trade for "valid until revoked" is
  that an admin holds the ring — `revoke_account_tokens/1` plus a new
  mint is how the key turns (`LocalAccounts.rotate_bot_token/2`).
  """
  @spec issue_bot_token(String.t(), String.t()) :: {:ok, map()}
  def issue_bot_token(app_id, account_id) when is_uuid(app_id) and is_uuid(account_id) do
    mint_token(app_id, account_id, "read write", refresh: false, expires: false)
  end

  @doc """
  Mint a token-only account's key for one Matrix device
  (`LocalAccounts.issue_bot_matrix_token/3`): the Matrix API and that
  device, no refresh token and no expiry, as `issue_bot_token/2`. The app's
  ceiling is checked here as for every other grant, so the device id goes
  through the same rule a Matrix client's own sign-in does.
  """
  @spec issue_bot_matrix_token(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :invalid_client | :invalid_scope}
  def issue_bot_matrix_token(app_id, account_id, device_id)
      when is_uuid(app_id) and is_uuid(account_id) and is_binary(device_id) do
    # the two Matrix scopes, spelled as `check_scope_subset/2` below reads them
    scopes = "urn:matrix:client:api:* urn:matrix:client:device:" <> device_id

    case AccountRepo.get(OauthApp, app_id) do
      nil ->
        {:error, :invalid_client}

      %OauthApp{} = app ->
        with :ok <- check_scope_subset(scopes, app.scopes) do
          mint_token(app_id, account_id, scopes, refresh: false, expires: false)
        end
    end
  end

  @doc """
  Mint one more access token for an ordinary account, valid for
  `ttl_seconds` (the caller has already bounded it). Nothing else the
  account holds is touched — a personal token is added, never a swap.
  """
  @spec issue_personal_token(integer(), integer(), pos_integer()) :: {:ok, map()}
  def issue_personal_token(app_id, account_id, ttl_seconds)
      when is_uuid(app_id) and is_uuid(account_id) and is_integer(ttl_seconds) and
             ttl_seconds > 0 do
    mint_token(app_id, account_id, "read write", refresh: false, ttl: ttl_seconds)
  end

  @doc """
  Revoke every live token bound to an account. Returns how many turned.
  """
  @spec revoke_account_tokens(String.t()) :: non_neg_integer()
  def revoke_account_tokens(account_id) when is_uuid(account_id) do
    revoke(from(t in OauthAccessToken, where: t.account_id == ^account_id and is_nil(t.revoked_at)))
  end

  @doc """
  The sessions an account holds whose scopes carry `prefix` (a fixed scope
  prefix, such as a Matrix device's): each token not revoked that is still
  live or can still be refreshed, with its scopes, its app's name and when
  it was last used. A refresh revokes the token it replaces, so one
  sign-in is one row here.
  """
  @spec scoped_sessions(String.t(), String.t()) :: [
          %{scopes: [String.t()], app_name: String.t() | nil, last_used_at: DateTime.t() | nil}
        ]
  def scoped_sessions(account_id, prefix) when is_uuid(account_id) and is_binary(prefix) do
    now = utc_now()
    # the prefix is ours, not a caller's: escape LIKE's own characters all the same
    pattern = "%" <> String.replace(prefix, ~r/[\\%_]/, "\\\\\\0") <> "%"

    from(t in OauthAccessToken,
      join: a in OauthApp,
      on: a.id == t.app_id,
      where:
        t.account_id == ^account_id and is_nil(t.revoked_at) and
          (is_nil(t.expires_at) or t.expires_at > ^now or not is_nil(t.refresh_token_hash)) and
          like(t.scopes, ^pattern),
      select: %{scopes: t.scopes, app_name: a.name, last_used_at: t.last_used_at}
    )
    |> AccountRepo.all()
    |> Enum.map(&%{&1 | scopes: split_scopes(&1.scopes)})
  end

  @doc """
  Revoke every token of the account that carries `scope` exactly (one of
  its scopes is `scope`), such as all sign-ins of one Matrix device.
  Answers how many were revoked.
  """
  @spec revoke_scoped(String.t(), String.t()) :: non_neg_integer()
  def revoke_scoped(account_id, scope) when is_uuid(account_id) and is_binary(scope) and scope != "" do
    pattern = "%" <> String.replace(scope, ~r/[\\%_]/, "\\\\\\0") <> "%"

    ids =
      from(t in OauthAccessToken,
        where: t.account_id == ^account_id and is_nil(t.revoked_at) and like(t.scopes, ^pattern),
        select: {t.id, t.scopes}
      )
      |> AccountRepo.all()
      # LIKE finds `scope` inside a longer one too; only an exact scope counts
      |> Enum.filter(fn {_, scopes} -> scope in split_scopes(scopes) end)
      |> Enum.map(&elem(&1, 0))

    case ids do
      [] -> 0
      ids -> revoke(from(t in OauthAccessToken, where: t.id in ^ids and is_nil(t.revoked_at)))
    end
  end

  # Every revocation comes through here but a refresh's, which puts a new token
  # in the old one's place. The tokens may have been a Matrix device's, and
  # then sukhi-matrix hears of it. Answers how many were revoked.
  defp revoke(query) do
    {n, revoked} =
      query
      |> select([t], {t.account_id, t.scopes})
      |> AccountRepo.update_all(set: [revoked_at: utc_now()])

    :ok = SukhiFedi.MatrixServer.signed_out(revoked)
    n
  end

  # ── internals ────────────────────────────────────────────────────────────

  # Access tokens previously never expired (expires_at NULL), so a leaked
  # bearer was valid forever. Give every minted token a finite absolute
  # lifetime; verify_bearer already rejects an expired one. The one
  # exception is `expires: false` for token-only accounts (see
  # `issue_bot_token/2`).
  @token_ttl_seconds 90 * 24 * 60 * 60

  defp mint_token(app_id, account_id, scopes, opts) do
    with_refresh? = Keyword.fetch!(opts, :refresh)
    access = generate_token()
    refresh = if with_refresh?, do: generate_token(), else: nil

    ttl = Keyword.get(opts, :ttl, @token_ttl_seconds)

    expires_at =
      if Keyword.get(opts, :expires, true),
        do: utc_now() |> DateTime.add(ttl, :second),
        else: nil

    attrs = %{
      token_hash: hash(access),
      refresh_token_hash: refresh && hash(refresh),
      app_id: app_id,
      account_id: account_id,
      scopes: scopes,
      expires_at: expires_at
    }

    {:ok, _row} =
      %OauthAccessToken{}
      |> OauthAccessToken.changeset(attrs)
      |> AccountRepo.insert()

    {:ok,
     %{
       access_token: access,
       refresh_token: refresh,
       token_type: "Bearer",
       scope: scopes,
       created_at: System.system_time(:second),
       expires_in: expires_at && ttl
     }}
  end

  # Atomically claim a code: the same SQL statement marks it used and
  # returns it only if it was previously unused and unexpired. This
  # closes the replay race even with multiple concurrent token requests.
  defp claim_code(code, app_id) when is_binary(code) do
    h = hash(code)
    now = utc_now()

    {n, rows} =
      from(c in OauthAuthorizationCode,
        where:
          c.code_hash == ^h and c.app_id == ^app_id and is_nil(c.used_at) and
            c.expires_at > ^now,
        select: c
      )
      |> AccountRepo.update_all(set: [used_at: now])

    case {n, rows} do
      {1, [row]} -> {:ok, row}
      _ -> {:error, :invalid_grant}
    end
  end

  defp claim_code(_, _), do: {:error, :invalid_grant}

  defp find_refresh_token(token, app_id) when is_binary(token) do
    h = hash(token)

    case AccountRepo.get_by(OauthAccessToken, refresh_token_hash: h, app_id: app_id) do
      nil -> {:error, :invalid_grant}
      %OauthAccessToken{revoked_at: %DateTime{}} -> {:error, :invalid_grant}
      tok -> {:ok, tok}
    end
  end

  defp find_refresh_token(_, _), do: {:error, :invalid_grant}

  defp load_token(%OauthAccessToken{} = tok) do
    app = AccountRepo.get(OauthApp, tok.app_id)

    account =
      case tok.account_id do
        nil -> nil
        id -> Accounts.get(id)
      end

    {:ok, %{account: account, app: app, scopes: split_scopes(tok.scopes), token_id: tok.id}}
  end

  defp check_redirect_uri(%OauthApp{redirect_uri: registered}, requested)
       when is_binary(requested) do
    if requested in String.split(registered, ~r/\s+/, trim: true) do
      :ok
    else
      {:error, :invalid_redirect_uri}
    end
  end

  defp check_redirect_uri(_, _), do: {:error, :invalid_redirect_uri}

  defp check_redirect_uri_equals(a, b) when is_binary(a) and is_binary(b) and a == b, do: :ok
  defp check_redirect_uri_equals(_, _), do: {:error, :invalid_redirect_uri}

  # The one place that says whether an app may ask for a scope. A scope is
  # granted when the app registered it — with one family that cannot be
  # listed ahead: Matrix names the device in the scope itself
  # (`urn:matrix:client:device:<id>`, Client-Server API "OAuth 2.0 API" →
  # Scope), and the client picks the id. An app that may use the Matrix API
  # (`urn:matrix:client:api:*`) may name any well-formed device id: at least
  # 10 unreserved characters, as the spec asks.
  @matrix_api "urn:matrix:client:api:*"
  @matrix_device "urn:matrix:client:device:"

  # Clients still ask in the names from before the spec settled them (FluffyChat:
  # `urn:matrix:org.matrix.msc2967.client:…`, plus `openid`). They are the same
  # scopes, so a code is minted under the stable names and nothing downstream
  # has to know both. `openid` is dropped for a Matrix request only: we issue no
  # ID token.
  @matrix_unstable "urn:matrix:org.matrix.msc2967.client:"

  defp matrix_scopes(scopes) do
    names = scopes |> split_scopes() |> Enum.map(&String.replace_prefix(&1, @matrix_unstable, "urn:matrix:client:"))
    names = if @matrix_api in names, do: names -- ["openid"], else: names
    Enum.join(names, " ")
  end

  defp check_scope_subset(requested, granted) do
    grant = MapSet.new(split_scopes(granted))

    if Enum.all?(split_scopes(requested), &granted?(&1, grant)),
      do: :ok,
      else: {:error, :invalid_scope}
  end

  defp granted?(@matrix_device <> device_id, grant),
    do: MapSet.member?(grant, @matrix_api) and Regex.match?(~r/\A[A-Za-z0-9\-._~]{10,}\z/, device_id)

  defp granted?(scope, grant), do: MapSet.member?(grant, scope)

  defp normalize_scopes(nil), do: "read"
  defp normalize_scopes(""), do: "read"
  defp normalize_scopes(s) when is_binary(s), do: s |> split_scopes() |> Enum.join(" ")
  defp normalize_scopes(list) when is_list(list), do: Enum.join(list, " ")

  defp split_scopes(s) when is_binary(s), do: String.split(s, ~r/\s+/, trim: true)
  defp split_scopes(_), do: []

  defp generate_token, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

  defp hash(value) when is_binary(value),
    do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp utc_now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
