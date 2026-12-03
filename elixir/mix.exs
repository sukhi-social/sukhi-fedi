# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiFedi.MixProject do
  use Mix.Project

  # The single source of truth lives at the repo root in `VERSION`.
  # Both `:sukhi_fedi` and `:sukhi_api` read from it, the release CI
  # bumps it once and tags off the same string, so /nodeinfo/2.1 and
  # /api/v1/instance can never drift.
  @external_resource Path.expand("../VERSION", __DIR__)
  @version Path.expand("../VERSION", __DIR__) |> File.read!() |> String.trim()

  def project do
    [
      app: :sukhi_fedi,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :os_mon],
      mod: {SukhiFedi.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Code the gateway and delivery must decide identically (UrlGuard).
      {:sukhi_shared, path: "../shared"},

      # HTTP server
      {:bandit, "~> 1.5"},
      {:plug, "~> 1.16"},

      # JSON — our own code uses the stdlib `JSON` module (Elixir 1.18+);
      # Jason is kept only because ex_aws's `json_codec` and Plug.Parsers'
      # `json_decoder` reference it directly (see config + router.ex).
      {:jason, "~> 1.4"},

      # JSON-LD → RDF + canonicalization (URDNA2015/RDFC-1.0), for the
      # RsaSignature2017 LD signatures in SukhiFedi.Fedi (the native
      # replacement of the Bun fedify service). json_ld's default HTTP
      # loader is never used: contexts are vendored in priv/fedify/contexts
      # and served by Fedi.Canon.ContextLoader.
      {:rdf, "~> 3.0"},
      {:json_ld, "~> 1.0"},

      # Signatures + JSON-LD in Rust (NIF), reached only through
      # SukhiFedi.Fedi.Ojak. Off by default (OJAK_SHADOW / OJAK_LD_BACKEND).
      # On Linux `mix deps.compile` downloads the prebuilt library for the
      # platform (musl included) and checks its SHA-256 — no Rust in the
      # image. Pinned to a tag: ojak-ex is young and its API may change.
      {:ojak, github: "sukhi-social/ojak-ex", tag: "v0.1.3"},

      # Postgres for the job queues (Oban); the business data is in hosigraph
      {:ecto_sql, "~> 3.11"},
      {:postgrex, "~> 0.18"},

      # The business data: an Ecto adapter over hosigraph (docs/STORE.md). Needs
      # libhosi at compile time (see the ecto_hosi README). The adapter lives in
      # the hosigraph repository (ecto_hosi/), where it asks for the sibling
      # hosigraph-ex, which a sparse checkout does not have; so `hosi` is named
      # here, with override. `HOSI_PATH` points it at a hosigraph-ex checkout,
      # `ECTO_HOSI_PATH` builds against a checkout of the adapter itself.
      ecto_hosi_dep(),
      hosi_dep(),

      # Job queue
      {:oban, "~> 2.18"},

      # NATS client
      {:gnat, "~> 1.8"},

      # HTTP client
      {:req, "~> 0.5"},

      # S3-compatible object store client (talks to the rustfs
      # accessory in prod; can point at minio / AWS S3 / etc. via
      # S3_ENDPOINT). ex_aws needs its own HTTP + XML deps because
      # it predates Req.
      {:ex_aws, "~> 2.5"},
      {:ex_aws_s3, "~> 2.5"},
      {:hackney, "~> 4.9"},
      {:sweet_xml, "~> 0.7"},

      # libvips (NIF) — remote media proxy の WebP 変換レイヤー
      # (Web.MediaTranscode)。precompiled の NIF + libvips が hex /
      # GitHub releases から落ちてくるので、alpine(musl) の build /
      # runtime に追加パッケージは要らない(libstdc++ は既にある)。
      {:vix, "~> 0.40"},

      # Lightweight observability: telemetry + PromEx (Prometheus).
      # Distributed tracing is intentionally omitted — use structured
      # Logger messages and Prometheus histograms instead.
      {:telemetry, "~> 1.2"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.1"},
      {:prom_ex, "~> 1.9"},

      # Rate limiting (ETS-backed, node-local).
      {:hammer, "~> 6.1"},

      # Password hashing for local accounts.
      {:argon2_elixir, "~> 4.0"},

      # SMTP client for transactional mail (email verification / login
      # codes). Prod points it at OCI Email Delivery via SMTP_* env vars;
      # without them the Mailer falls back to a log transport.
      {:gen_smtp, "~> 1.2"},

      # WebAuthn (passkey) attestation/assertion verification. The
      # credential and challenge storage stays in our own tables; Wax
      # only does the spec-heavy byte checking — same "lean on a focused
      # lib for exactly its slice" call as fedify for HTTP signatures.
      {:wax_, "~> 0.7"},

      # HTML sanitisation (allow-list) for note content and account bios —
      # both local input and federated remote HTML — before they reach the
      # SPA's `{@html}` sinks. Mastodon's model: sanitise on the way in.
      {:html_sanitize_ex, "~> 1.4"},

      # Markdown → HTML for the static legal pages (terms/privacy). Pure
      # Elixir, used at compile time only; the rendered HTML is baked into
      # the release, so serving it at runtime can't fail.
      {:earmark, "~> 1.4"},

      # Benchmarks (elixir/bench/), measured by CodSpeed in walltime mode.
      # benchee_codspeed is not on Hex yet, so it comes from GitHub, pinned to
      # a commit like `ojak` above. Dev only: it never reaches the release.
      {:benchee, "~> 1.3", only: :dev, runtime: false},
      {:benchee_codspeed,
       github: "sukhi-social/benchee_codspeed",
       ref: "a8d26f51667606b020fe6389c5047bb868ce8ed5",
       only: :dev,
       runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:bypass, "~> 2.1", only: :test},
      {:mox, "~> 1.0", only: :test}
    ]
  end

  defp ecto_hosi_dep do
    case System.get_env("ECTO_HOSI_PATH") do
      nil ->
        {:ecto_hosi,
         github: "sukhi-social/hosigraph", sparse: "ecto_hosi", tag: "ecto-hosi-v0.2.1"}

      path ->
        {:ecto_hosi, path: path, override: true}
    end
  end

  # The hosigraph commit is the one mix.lock pins, and the CI action `libhosi`
  # builds libhosi from that same commit. It is not hosigraph v0.2.0 on purpose:
  # that release removed the `dtlv` khana (`[:dtlv, exe]`, "bad :khana"), which
  # SukhiFedi.Repo still opens with; moving to it means moving to the
  # `dtlv-repl` khana first. The commit is the head of hosigraph's `backup-0.2`
  # branch: the earlier pin plus the `backup` call `Maintenance.Backup` uses.
  defp hosi_dep do
    case System.get_env("HOSI_PATH") do
      nil ->
        {:hosi,
         github: "sukhi-social/hosigraph",
         sparse: "hosigraph-ex",
         ref: "c40b8857073b86ecf3e6f50fe848134a10dd6194",
         override: true}

      path ->
        {:hosi, path: path, override: true}
    end
  end

end
