# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiFedi.Application do
  @moduledoc false

  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    # A fresh process is always open; this also overwrites a marker left
    # `closed` by the drain before the shutdown that led to this boot.
    SukhiShared.Intake.boot()

    instance_config = SukhiShared.InstanceConfig.load()
    Application.put_env(:sukhi_fedi, :instance_config, instance_config)

    # The operator's own terms and privacy policy, read once, before any
    # request: a bad directory stops the start here.
    legal_documents = SukhiFedi.Legal.Documents.install!(instance_config)
    Logger.info("legal_documents source=#{inspect(legal_documents)}")

    :ok = SukhiFedi.Addon.Registry.verify_abi!()

    core_children =
      List.flatten([
        SukhiFedi.PromEx,
        SukhiFedi.Repo,
        # The accounts' PostgreSQL connection and its tables.
        SukhiFedi.AccountRepo,
        SukhiFedi.AccountRepo.Migrate,
        # The job queues' PostgreSQL connection, its tables, and (below) Oban.
        SukhiFedi.Queue.children(),
        # FEP-f799: the delivery worker's copy of the resting notices (records in PostgreSQL).
        SukhiFedi.Fedi.DeliverySuspension.children(),
        nats_connection(),
        SukhiFedi.Cache.Ets,
        # Finch powers outbound HTTP from the federation fetcher and the
        # nodeinfo-monitor addon. Outbound ActivityPub delivery lives on
        # the separate delivery node; this pool does not carry that traffic.
        {Finch,
         name: SukhiFedi.Finch,
         pools: %{
           default: [size: 50, count: 4]
         }},
        # The web fronts behind this gateway: reads each one's
        # /.sukhi/web.json. The required instance config is validated before
        # this process starts. After Finch.
        SukhiFedi.Web.Upstreams.Registry,
        # Native fedify.*.v1 NATS service (SukhiFedi.Fedi) — replaces the
        # Bun sidecar. It shares the `fedify-workers` queue group with any
        # Bun replica still running, so cutover is "stop the bun container".
        # After Cache.Ets (key cache) and Finch (remote fetch).
        nats_fedi_service(),
        {Oban, [name: SukhiFedi.Oban] ++ SukhiFedi.Queue.oban_config()},
        # Records one host-resource row per interval into metric_samples so
        # the series accrues for offline analysis. :ignore (no-op) unless
        # :metrics sample_interval_ms is set — the test env leaves it off.
        SukhiFedi.Metrics.Sampler,
        # Pull Federation: counters folded into pull_stats in batches, the
        # task pool the puller runs pulls in, and the puller itself (:ignore
        # when :pull_federation tick_ms is nil, as in the test env).
        {SukhiShared.PullStats, repo: SukhiFedi.AccountRepo},
        {Task.Supervisor, name: SukhiFedi.PullFederation.TaskSup},
        # Federation.NoteRefill: shells fetched again from their origin
        {Task.Supervisor, name: SukhiFedi.Federation.RefillSup},
        SukhiFedi.PullFederation.Puller,
        # Holds the latest L4 telemetry snapshot the WebTransport edge relay
        # (wt-relay, x64) publishes over NATS, for the /admin/system page. After
        # the Gnat connection above; subscribes lazily and retries if NATS isn't
        # up yet, so it never blocks boot.
        nats_wt_telemetry()
      ])

    children = core_children ++ SukhiFedi.Addon.Registry.children() ++ [endpoint()]

    opts = [strategy: :one_for_one, name: SukhiFedi.Supervisor]
    result = Supervisor.start_link(children, opts)

    # Once the store is open, SIGTERM no longer reaches the VM (seen on hosigraph; what takes the
    # handler over is not confirmed), and `podman stop` ends in SIGKILL. Put the VM's handler back.
    :ok = :os.set_signal(:sigterm, :handle)

    # rustfs accessory might not be reachable yet on the very first boot,
    # so do this fire-and-forget. ensure_bucket/0 logs failures and is
    # idempotent.
    Task.start(fn -> SukhiFedi.Addons.Media.Bootstrap.ensure_bucket() end)

    # 再起動のたび、まだ引けていない followee の outbox backfill を
    # pending にする。こちらから follow した過去の分は Accept ハンドラを
    # 通っていないので、これが無いと永久に静かなまま。冪等（取り込みは
    # `ap_id` unique、enqueue は Oban の unique 窓）。テストでは off。
    if Application.get_env(:sukhi_fedi, :backfill_on_boot, true) do
      Task.start(fn -> SukhiFedi.Federation.OutboxBackfill.pending_existing_on_boot() end)
    end

    result
  end

  # The HTTP listener. Last in the tree, and willing to share its port.
  #
  # Last, because opening :4000 is what tells the world we are ready.
  # Everything the router reaches — the repo, the caches, NATS, the
  # addons — is already up by the time we get here, so a boot that is
  # going to fail has failed before a single request could land on it.
  #
  # Sharing (SO_REUSEPORT), so that two BEAMs on one host can overlap while
  # a deploy swaps versions (start the new one before stopping the old one):
  # without it the newcomer dies on eaddrinuse; with it, the kernel hands
  # new connections to either instance during the seconds they overlap, and
  # to the survivor after. Both are the same app against the same database,
  # which is what running two replicas would mean anyway. (Under haloy each
  # version is its own container, so the overlap is not on one port; the
  # option is kept because it costs nothing there and the next deployer on
  # a plain host will need it.)
  #
  # What it costs: a stale VM nobody reaped would quietly take a share
  # of traffic instead of loudly refusing to start. The deployer stops
  # the process it replaces, so that would be a supervision failure rather
  # than an ordinary day.
  defp endpoint do
    {Bandit,
     plug: SukhiFedi.Web.Router,
     port: 4000,
     thousand_island_options: [transport_options: [reuseport: true]]}
  end

  # NATS is optional (SukhiFedi.Config.nats_enabled?/0): off, none of these
  # children exist, and the callers that publish already tolerate no :gnat.
  defp nats_connection do
    if SukhiFedi.Config.nats_enabled?(),
      do: [{Gnat.ConnectionSupervisor, nats_connection_settings()}],
      else: []
  end

  defp nats_fedi_service do
    if SukhiFedi.Config.nats_enabled?(),
      do: [{Gnat.ConsumerSupervisor, fedi_consumer_settings()}],
      else: []
  end

  defp nats_wt_telemetry do
    if SukhiFedi.Config.nats_enabled?(), do: [SukhiFedi.WtRelayTelemetry], else: []
  end

  defp fedi_consumer_settings do
    %{
      connection_name: :gnat,
      module: SukhiFedi.Fedi.Service,
      subscription_topics: [
        %{topic: "fedify.>", queue_group: "fedify-workers"}
      ]
    }
  end

  defp nats_connection_settings do
    nats_cfg = Application.get_env(:sukhi_fedi, :nats, [])
    host = Keyword.get(nats_cfg, :host, "127.0.0.1")
    port = Keyword.get(nats_cfg, :port, 4222)

    %{
      name: :gnat,
      connection_settings: [
        %{host: host, port: port}
      ]
    }
  end
end
