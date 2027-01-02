# SPDX-License-Identifier: AGPL-3.0-or-later
import Config

instance_config = SukhiShared.InstanceConfig.load_or_default()

nodeinfo_monitor_configured =
  SukhiShared.InstanceConfig.addon_enabled?(instance_config, "nodeinfo_monitor")

config :sukhi_fedi, :instance_config, instance_config

config :sukhi_fedi,
       :frontend_configured,
       SukhiShared.InstanceConfig.frontend_configured?(instance_config)

config :sukhi_fedi, :nodeinfo_monitor_configured, nodeinfo_monitor_configured

# The :matrix addon (docs/MATRIX_POLYJUICE_PLAN.ja.md) runs only when
# instance.json says `"addons": {"matrix": true}` — ENABLED_ADDONS=all is not enough.
config :sukhi_fedi,
       :matrix_configured,
       SukhiShared.InstanceConfig.addon_enabled?(instance_config, "matrix")

# The Matrix room rules written in sara (sara/matrix/runtime, built with cc.sh).
# Set, the binary runs as a shadow of polyjuice_util's rules: asked the same
# question, its disagreements logged, its answer not used (Matrix.Rules).
# Only where the matrix addon is on: nothing else asks the rules.
case {SukhiShared.InstanceConfig.addon_enabled?(instance_config, "matrix"),
      System.get_env("MATRIX_SARA_BIN")} do
  {true, bin} when is_binary(bin) and bin != "" ->
    config :sukhi_fedi, :matrix_sara_bin, bin
    config :sukhi_fedi, :shadow_backends, matrix_rules: SukhiFedi.Matrix.Rules.Sara

  _ ->
    :ok
end

# Who may introspect tokens (SukhiFedi.OAuth.Introspection): sukhi-matrix.
# Both unset → no such endpoint.
case {System.get_env("OAUTH_INTROSPECTION_CLIENT_ID", ""),
      System.get_env("OAUTH_INTROSPECTION_CLIENT_SECRET", "")} do
  {"", ""} ->
    :ok

  {id, secret} when id != "" and byte_size(secret) >= 32 ->
    unless Enum.all?([id, secret], &Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, &1)) do
      raise "OAUTH_INTROSPECTION_CLIENT_ID and _SECRET may hold only A-Z a-z 0-9 . _ ~ -"
    end

    config :sukhi_fedi, :introspection_client, {id, secret}

  _ ->
    raise "OAUTH_INTROSPECTION_CLIENT_ID and OAUTH_INTROSPECTION_CLIENT_SECRET " <>
            "(32 characters or more) must be set together"
end

# Where sukhi-matrix is, for what we ask of it (SukhiFedi.MatrixServer): the
# Matrix part of a user's settings. It is shown the client above.
case System.get_env("MATRIX_SERVER_URL", "") do
  "" ->
    :ok

  url ->
    unless Regex.match?(~r{\Ahttps?://[^/?#@\s]+/?\z}, url) do
      raise "MATRIX_SERVER_URL must be http(s)://host[:port], with no path"
    end

    if System.get_env("OAUTH_INTROSPECTION_CLIENT_ID", "") == "" do
      raise "MATRIX_SERVER_URL needs OAUTH_INTROSPECTION_CLIENT_ID and _SECRET"
    end

    config :sukhi_fedi, :matrix_server_url, String.trim_trailing(url, "/")
end

config :sukhi_fedi,
       :unauthenticated_redirect,
       SukhiShared.InstanceConfig.unauthenticated_redirect(instance_config)

# Public-facing domain used in nodeinfo/webfinger/ActivityPub URLs.
# In prod, fetch_env! crashes the release on a missing DOMAIN rather than
# silently minting localhost:4000 URIs into outbound IDs and keyIds.
if config_env() == :prod do
  config :sukhi_fedi, :domain, System.fetch_env!("DOMAIN")
else
  config :sukhi_fedi, :domain, System.get_env("DOMAIN", "localhost:4000")
end

# Bearer for the JSON metrics endpoint (/api/metrics). Unset → the route
# 404s (feature off); set it to expose the host-resource history/snapshot
# to offline analysis. Generate with `openssl rand -hex 32`.
config :sukhi_fedi, :metrics_token, System.get_env("METRICS_TOKEN")
config :sukhi_fedi, :gitops_status_path, System.get_env("GITOPS_STATUS_PATH")

# Where gov (web-gov, the admin screens) lives. Unset → `https://gov.<DOMAIN's
# host>`. Every `/admin` page links to the same screen there
# (`SukhiFedi.Web.Admin.Gov`, docs/GOV_PLAN.ja.md step 4).
config :sukhi_fedi, :gov_url, System.get_env("GOV_URL")

# Translating posts for the reader (docs/TRANSLATION.md). The server's own
# translator is a LibreTranslate instance the operator runs — unset means there
# is none (people with their own DeepL key can still translate). It is the
# operator's address, never one a user or a remote server supplies.
#   TRANSLATE_MAX_FLIGHT — how many translations that instance runs at once;
#   more are told to come back in a few seconds. Provisional: set it from a load test.
config :sukhi_fedi, :libretranslate_url, System.get_env("LIBRETRANSLATE_URL")
config :sukhi_fedi, :libretranslate_api_key, System.get_env("LIBRETRANSLATE_API_KEY")

config :sukhi_fedi,
       :translate_max_flight,
       String.to_integer(System.get_env("TRANSLATE_MAX_FLIGHT", "2"))

# Whether signup needs an invite code.
#   INVITE_REQUIRED=true  (default) — invite-only, as sukhi grew up.
#   INVITE_REQUIRED=false           — anyone may register.
# The mailbox is still proven either way: an address is how somebody
# finds their way back after losing the account. Codes keep working
# when the door is open — an invited newcomer still follows whoever
# invited them.
config :sukhi_fedi,
       :invite_required,
       System.get_env("INVITE_REQUIRED", "true") != "false"

# Whether new applications to join (docs/JOIN.md) are taken.
#   JOIN_APPLICATIONS=open   (default)
#   JOIN_APPLICATIONS=closed — no new application. Someone who already applied
#     keeps the rest of the path (the receipt, the edit link, the entry link),
#     and signing up with an invite code is not touched.
# Anything else stops the boot: a misspelled "closed" must not leave it open.
config :sukhi_fedi,
       :join_open,
       (case System.get_env("JOIN_APPLICATIONS", "open") |> String.trim() |> String.downcase() do
          v when v in ["", "open"] -> true
          "closed" -> false
          v -> raise "JOIN_APPLICATIONS must be open or closed, got: #{inspect(v)}"
        end)

# Who the server shows as the person to reach (Mastodon's "contact account"
# in /api/v1,v2/instance). Unset → the oldest local admin, so a server
# whose admin never set this still shows a person rather than nobody.
#   INSTANCE_CONTACT=kuro   — a local username, without the @
config :sukhi_fedi, :instance_contact, System.get_env("INSTANCE_CONTACT")

# Which bundled /terms and /privacy set to serve, when the instance config
# names no legal.dir of its own. No default: an instance must name the set
# (LEGAL_FLAVOR), or the gateway refuses to start.
#   LEGAL_FLAVOR=sukhi     — the server's own wording in priv/legal/*.md
#   LEGAL_FLAVOR=natadeco  — the board wording in priv/legal/natadeco/*.md
# Both sets are baked into the release; this only chooses between them.
legal_flavor =
  case System.get_env("LEGAL_FLAVOR", "") do
    "" -> nil
    "sukhi" -> :sukhi
    "natadeco" -> :natadeco
    other -> raise ArgumentError, "LEGAL_FLAVOR must be sukhi or natadeco, got #{inspect(other)}"
  end

if legal_flavor do
  config :sukhi_fedi, :legal_flavor, legal_flavor
end

# WebTransport のエッジ（karutte, webtransport.f3liz.casa）。`WT_TICKET_KEY` は入場チケットを
# 署名する Ed25519 の秘密鍵（生 32 バイト seed の base64）。公開鍵は karutte の `:ticket_pubkey`
# に置く。未設定なら `/api/wt` は 503（発券しない）。
config :sukhi_fedi, :wt_ticket_key, System.get_env("WT_TICKET_KEY")

config :sukhi_fedi,
       :wt_endpoint,
       System.get_env("WT_ENDPOINT", "https://webtransport.f3liz.casa/wt")

# Server-rendered HTML preview for logged-out visitors and crawlers
# (SukhiFedi.Web.PublicPreviewController): a shared `/@alice` or note link
# unfurls with a title and a picture. The gateway holds no page of its own.
#   PUBLIC_PREVIEW=off  (default) — no preview; AP JSON as before, the page
#                                   is the web front's.
#   PUBLIC_PREVIEW=meta           — only OG/Twitter-card + JSON-LD head meta.
#   PUBLIC_PREVIEW=full           — meta + a readable static body.
# Only public-visibility content is ever rendered. Off by default so a
# quiet instance shows strangers nothing until an operator opts in.
public_preview =
  case System.get_env("PUBLIC_PREVIEW", "off") do
    "meta" -> :meta
    "full" -> :full
    _ -> :off
  end

config :sukhi_fedi, :public_preview, public_preview

# ojak-ex (Rust signatures + JSON-LD NIF), reached only through
# `SukhiFedi.Fedi.Ojak`. Both switches default off, so ojak is loaded but
# never called unless asked:
#   OJAK_SHADOW=1          verifiers also ask ojak and log disagreements
#                          (their own answer is still the one used)
#   OJAK_LD_BACKEND=ojak   RsaSignature2017 sign/verify through ojak
config :sukhi_fedi, :ojak_shadow, System.get_env("OJAK_SHADOW") == "1"

config :sukhi_fedi,
       :ld_backend,
       if(System.get_env("OJAK_LD_BACKEND") == "ojak", do: :ojak, else: :native)

# Whether the preview pages invite indexing. Defaults to the quiet
# `noindex, nofollow`; a public instance sets PUBLIC_PREVIEW_ROBOTS to
# `index, follow` (or any meta-robots string) to be crawled.
config :sukhi_fedi,
       :public_preview_robots,
       System.get_env("PUBLIC_PREVIEW_ROBOTS", "noindex, nofollow")

# Addon selection.
#   ENABLED_ADDONS: comma list of ids, or "all" (default).
#   ADDON_PRESETS:  comma list of preset ids (see SukhiFedi.Addon.Presets).
#                   Expanded and unioned with ENABLED_ADDONS.
#   DISABLE_ADDONS: comma list of ids to always exclude (deny-list wins).
presets =
  System.get_env("ADDON_PRESETS", "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.to_atom/1)

# When ADDON_PRESETS is set, it becomes the effective allowlist (union
# with any explicit ENABLED_ADDONS list). ENABLED_ADDONS=all only wins
# if it was *explicitly* set; the implicit default ("all" when unset)
# yields to the preset so operators who pick a preset aren't surprised
# by every addon silently turning on.
enabled_addons =
  case {System.get_env("ENABLED_ADDONS"), presets} do
    {nil, []} ->
      :all

    {nil, ids} ->
      SukhiFedi.Addon.Presets.expand(ids)

    {"all", _} ->
      :all

    {"", []} ->
      :all

    {"", ids} ->
      SukhiFedi.Addon.Presets.expand(ids)

    {csv, ids} ->
      explicit = csv |> String.split(",", trim: true) |> Enum.map(&String.to_atom/1)
      Enum.uniq(SukhiFedi.Addon.Presets.expand(ids) ++ explicit)
  end

disabled_addons =
  System.get_env("DISABLE_ADDONS", "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.to_atom/1)

config :sukhi_fedi, :enabled_addons, enabled_addons
config :sukhi_fedi, :disabled_addons, disabled_addons

# ── Object storage (S3-compatible, rustfs in prod) ───────────────────────
# media.ex の uploads はこの bucket に PutObject される。endpoint /
# 認証情報が無い env(test / 素の dev)では設定しない ─ persist_bytes が
# {:error, :not_configured} を返す。
endpoint = System.get_env("S3_ENDPOINT")

if endpoint do
  uri = URI.parse(endpoint)
  scheme = "#{uri.scheme}://"
  port = uri.port || if(uri.scheme == "https", do: 443, else: 80)

  config :ex_aws, :s3,
    scheme: scheme,
    host: uri.host,
    port: port,
    region: System.get_env("S3_REGION", "us-east-1")

  config :ex_aws,
    access_key_id: System.fetch_env!("S3_ACCESS_KEY_ID"),
    secret_access_key: System.fetch_env!("S3_SECRET_ACCESS_KEY"),
    json_codec: Jason

  config :sukhi_fedi, :s3,
    bucket: System.get_env("S3_BUCKET", "media"),
    inbound_bucket: System.get_env("S3_INBOUND_BUCKET", "inbound"),
    outbound_bucket: System.get_env("S3_OUTBOUND_BUCKET", "outbound"),
    enabled: true
else
  config :sukhi_fedi, :s3, enabled: false
end

# ── Transactional mail (OCI Email Delivery or any SMTP relay) ────────────
# Verification / login codes go out through here. Without SMTP_HOST the
# Mailer uses the log transport: the mail lands in the logs instead of a
# mailbox — fine for dev, and an explicit "not wired up yet" in prod.
# For OCI Email Delivery: host smtp.email.<region>.oci.oraclecloud.com,
# port 587 (STARTTLS), the SMTP credentials of a user in the tenancy,
# and MAIL_FROM must be a registered approved sender.
smtp_host = System.get_env("SMTP_HOST")

cond do
  # test.exs pins the capture transport; don't let runtime override it.
  config_env() == :test ->
    :ok

  smtp_host ->
    config :sukhi_fedi, :mailer,
      transport: SukhiFedi.Mailer.SMTP,
      host: smtp_host,
      port: String.to_integer(System.get_env("SMTP_PORT", "587")),
      username: System.fetch_env!("SMTP_USERNAME"),
      password: System.fetch_env!("SMTP_PASSWORD"),
      from: System.fetch_env!("MAIL_FROM")

  true ->
    config :sukhi_fedi, :mailer,
      transport: SukhiFedi.Mailer.Log,
      from: System.get_env("MAIL_FROM", "no-reply@localhost")
end

# ── Applications to join (docs/JOIN.md) ─────────────────────────────────
# Who looks at applications, and on which weekdays that is fine. Until
# the admin screen holds these, the environment does.
#
#   JOIN_GREETER      the name shown on the form ("くろ"); unset → a plain
#                     "the person who runs this place" in each language.
#   JOIN_CHECK_DAYS   comma list of mon,tue,wed,thu,fri,sat,sun; unset →
#                     every day (so "tomorrow").
#   JOIN_UTC_OFFSET_HOURS  where the day line falls; default 9 (Japan).
join_days =
  "JOIN_CHECK_DAYS"
  |> System.get_env("")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.flat_map(fn d ->
    case Enum.find_index(~w(mon tue wed thu fri sat sun), &(&1 == String.downcase(d))) do
      nil -> []
      i -> [i + 1]
    end
  end)

config :sukhi_fedi, :join,
  greeter: System.get_env("JOIN_GREETER"),
  check_days: join_days,
  utc_offset_hours: String.to_integer(System.get_env("JOIN_UTC_OFFSET_HOURS", "9"))

# ── Web Push (VAPID / RFC 8292) ──────────────────────────────────────────
# Off unless a keypair is configured — the same shape as SMTP being the
# log transport until SMTP_HOST is set. Generate the pair once, out of
# band, and keep it: a keypair that changes invalidates every live
# subscription, because clients encrypted against the old public key.
#
#   VAPID_PUBLIC_KEY   P-256 public key, base64url. Not secret — the
#                      client needs it, and it goes out in the instance doc.
#   VAPID_PRIVATE_KEY  The signing key. Secret, handled like SMTP_PASSWORD
#                      / SECRET_KEY_BASE. Never logged, never sent out.
#   VAPID_SUBJECT      mailto: or https: contact a push service can reach
#                      about abuse (RFC 8292 §2.1).
vapid_public = System.get_env("VAPID_PUBLIC_KEY")

if vapid_public not in [nil, ""] do
  config :sukhi_fedi, :web_push,
    public_key: vapid_public,
    private_key: System.fetch_env!("VAPID_PRIVATE_KEY"),
    subject:
      System.get_env(
        "VAPID_SUBJECT",
        "mailto:admin@" <> System.get_env("DOMAIN", "localhost")
      )
end

# The business data is in hosigraph (docs/STORE.md); everything about it is
# read by SukhiFedi.Store.Config when the store starts. SUKHI_STORE used to
# choose between Datalevin and PostgreSQL. Only Datalevin is left, so a node
# still asking for the other one stops here, rather than starting on an empty
# store and looking healthy.
case System.get_env("SUKHI_STORE") do
  value when value in [nil, "", "datalevin"] ->
    :ok

  other ->
    raise "SUKHI_STORE=#{other}: the PostgreSQL store is gone and only Datalevin is left. " <>
            "Unset SUKHI_STORE. PostgreSQL (DB_*) holds accounts, the outbox and job queues."
end

if config_env() == :prod do
  # PostgreSQL holds the accounts and how they sign in (`AccountRepo`), the job
  # queues (Oban's oban_jobs) and the raw blobs (`QueueRepo`). DB_* names it;
  # the delivery node reads the same variables. Each repo has its own pool of
  # DB_POOL_SIZE connections.
  db = [
    database: System.get_env("DB_NAME", "sukhi_fedi"),
    username: System.fetch_env!("DB_USER"),
    password: System.fetch_env!("DB_PASS"),
    hostname: System.get_env("DB_HOST", "localhost"),
    port: String.to_integer(System.get_env("DB_PORT", "5432")),
    pool_size: String.to_integer(System.get_env("DB_POOL_SIZE", "10")),
    # DBConnection drops a checkout that has waited longer than
    # queue_target for a whole queue_interval. Defaults 50 / 1000 ms.
    queue_target: String.to_integer(System.get_env("DB_QUEUE_TARGET_MS", "50")),
    queue_interval: String.to_integer(System.get_env("DB_QUEUE_INTERVAL_MS", "1000"))
  ]

  config :sukhi_fedi, SukhiFedi.QueueRepo, db
  config :sukhi_fedi, SukhiFedi.AccountRepo, db

  # Calls the api node may have running on this node at once
  # (SukhiFedi.RpcGate); the next is refused, not queued.
  config :sukhi_fedi,
         :rpc_max_in_flight,
         String.to_integer(System.get_env("RPC_MAX_IN_FLIGHT", "64"))

  # The front door for /api/* (SukhiFedi.Web.AdmissionQueue): requests running
  # at once, and the longest line. Past the first, a request gets a ticket
  # (503 + x-queue-ticket) and the client comes back for its turn.
  config :sukhi_fedi,
         :admission_max,
         String.to_integer(System.get_env("ADMISSION_MAX_IN_FLIGHT", "64"))

  config :sukhi_fedi,
         :admission_hold_ms,
         String.to_integer(System.get_env("ADMISSION_HOLD_MS", "300"))

  config :sukhi_fedi,
         :admission_max_wait_ms,
         String.to_integer(System.get_env("ADMISSION_MAX_WAIT_MS", "15000"))

  config :sukhi_fedi,
         :admission_max_wait_bg_ms,
         String.to_integer(System.get_env("ADMISSION_MAX_WAIT_BG_MS", "120000"))

  config :sukhi_fedi,
         :admission_queue_max,
         String.to_integer(System.get_env("ADMISSION_QUEUE_MAX", "500"))

  config :sukhi_fedi, :nats,
    host: System.get_env("NATS_HOST", "127.0.0.1"),
    port: String.to_integer(System.get_env("NATS_PORT", "4222")),
    # NATS_ENABLED=false: run without NATS at all (single-BEAM `combined`
    # release only). docs/ENV.md.
    enabled: System.get_env("NATS_ENABLED", "true") not in ["0", "false", "off", "no"]

  # Cookie-signing key for the admin web UI session. Must be stable
  # across deploys — rotating invalidates every logged-in admin
  # session. Generate with `openssl rand -hex 64`.
  config :sukhi_fedi, :secret_key_base, System.fetch_env!("SECRET_KEY_BASE")

  # Distributed-Erlang plugin nodes reachable via `:rpc`.
  # Comma-separated list of `<name>@<host>` atoms. Nodes not reachable at
  # request time are skipped; if none are reachable, `/api/v1/*` returns
  # 503. Example: `PLUGIN_NODES=api@api,api_admin@api-admin`.
  config :sukhi_fedi,
         :plugin_nodes,
         System.get_env("PLUGIN_NODES", "")
         |> String.split(",", trim: true)
         |> Enum.map(&String.to_atom/1)

  # Oban monitor queue concurrency override. NodeInfo polling fans out
  # one job per monitored instance; on a 1 GB box 5 parallel Finch
  # requests + JSON decode buffers is more than we want resident.
  # Config.config/3 shallow-merges keyword lists, so `:repo` and
  # `:plugins` come through from compile time unchanged. The `:queues`
  # list itself, though, is replaced wholesale — a queue missing from
  # here simply never drains in prod, quietly. Name every one. (Only
  # `monitor` was named until 2026-08-27, which left `inbound_archive`,
  # `outbound_archive`, `publish` and `preview` stopped in production.)
  # Defaults match the compile-time list in config/config.exs.
  config :sukhi_fedi, Oban,
    queues: [
      monitor: String.to_integer(System.get_env("OBAN_MONITOR_CONCURRENCY", "5")),
      inbound_archive:
        String.to_integer(System.get_env("OBAN_INBOUND_ARCHIVE_CONCURRENCY", "10")),
      outbound_archive:
        String.to_integer(System.get_env("OBAN_OUTBOUND_ARCHIVE_CONCURRENCY", "10")),
      suspension_hint:
        String.to_integer(System.get_env("OBAN_SUSPENSION_HINT_CONCURRENCY", "2")),
      publish: String.to_integer(System.get_env("OBAN_PUBLISH_CONCURRENCY", "5")),
      preview: String.to_integer(System.get_env("OBAN_PREVIEW_CONCURRENCY", "3")),
      backfill: String.to_integer(System.get_env("OBAN_BACKFILL_CONCURRENCY", "2")),
      import: String.to_integer(System.get_env("OBAN_IMPORT_CONCURRENCY", "10")),
      # one at a time, always: Maintenance.HollowRemote
      maintenance: 1
    ]
end

# Pull Federation (docs/PULL_FEDERATION.md). `PULL_FEDERATION=off` stops
# advertising the capability (FEP-844e) and answers /pull/v1/* with 404;
# followers on pull servers are then pushed to as before.
config :sukhi_shared, :pull_federation, System.get_env("PULL_FEDERATION", "on") != "off"

config :sukhi_fedi, :pull_federation,
  max_streams: String.to_integer(System.get_env("PULL_MAX_STREAMS", "16")),
  max_concurrent: String.to_integer(System.get_env("PULL_MAX_CONCURRENT", "4"))

# Dev runs the whole system as one BEAM (`make dev` boots combined/,
# which assembles gateway + delivery + api), so the api plugin node is
# this node. runtime.exs is evaluated inside the booting VM, so node()
# is already the real name here — including :nonode@nohost when nobody
# asked for distribution, which PluginPlug accepts for the local node.
if config_env() == :dev do
  config :sukhi_fedi, :plugin_nodes, [node()]
end
