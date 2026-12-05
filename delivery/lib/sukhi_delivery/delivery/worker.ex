# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiDelivery.Delivery.Worker do
  @moduledoc """
  Oban worker that HTTP-POSTs a signed ActivityPub Activity to a remote
  inbox.

  Cross-node Oban: the gateway inserts jobs into the shared `oban_jobs`
  table with this module name as a string (`worker:
  "SukhiDelivery.Delivery.Worker"`); only the delivery node's Oban
  supervisor polls the `:delivery` queue, so only delivery nodes execute
  these jobs.

  Idempotency: when the job args include `"activity_id"`, the worker
  consults `delivery_receipts` and skips the POST if the same
  `(activity_id, inbox_url)` tuple has already been delivered. On success
  a receipt is recorded.

  Signing happens here, in process: the actor's private key is read from the
  database and handed to `SukhiShared.HttpSignature` (the one place that
  builds a signature base); the key never rides a message bus. If there is
  no key the POST goes out unsigned and remote servers will 401/403 — Oban
  retries with exponential backoff (max_attempts: 10).
  """

  use Oban.Worker, queue: :delivery, max_attempts: 10
  import Ecto.Query

  alias SukhiDelivery.{QueueRepo, Repo, Delivery.SigSpec}
  alias SukhiDelivery.Schema.{Object, DeliveryReceipt}
  alias SukhiDelivery.Delivery.FollowersSync
  alias SukhiShared.DeliverySuspension.{Cache, Gate, Hint, Policy}
  alias SukhiShared.{HttpSignature, JWK}

  # Outbound archive runs on the gateway (it owns the S3/zstd deps). We hand
  # it the bytes we actually sent by inserting a job on the shared oban_jobs
  # table, naming the gateway worker as a string — the reverse of how the
  # gateway enqueues us. See SukhiFedi.Federation.OutboundArchive.
  @archive_worker "SukhiFedi.Federation.OutboundArchive"
  @archive_queue "outbound_archive"

  # FEP-f799 hint: a response may point at a resting notice (`Hint`). The
  # gateway fetches and judges it; this node only passes the address on.
  @hint_worker "SukhiFedi.Fedi.DeliverySuspension.Hint"
  @hint_queue "suspension_hint"
  @hint_unique_seconds 600

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    inbox_url = args["inbox_url"]
    activity_id = args["activity_id"]

    if already_delivered?(activity_id, inbox_url) do
      # Delivered some other way while it was held: give its place back.
      Cache.release({activity_id, inbox_url})
      :ok
    else
      case suspension_hold(args, inbox_url, DateTime.utc_now()) do
        {:snooze, seconds} -> {:snooze, seconds}
        :go -> do_deliver(job, args, activity_id, inbox_url)
      end
    end
  end

  @doc """
  FEP-f799: is this inbox resting, and if so for how many seconds? (docs/DELIVERY_SUSPENSION.md)

  `{:snooze, seconds}` while a notice is in effect for `inbox_url`: Oban puts
  the job back without counting an attempt (the Lite engine takes the
  attempt back off, `Oban.Engines.Lite.snooze_job/3`), so the backoff and the
  `max_attempts` ceiling are exactly where they were. The wait is the notice's
  effective end plus 0..`resume_jitter` seconds, so a crowd that was held
  together does not wake together. Every wake asks again, so a cancellation
  in the meantime lets the job go.

  `Create` / `Update` / `Undo` of a `DeliverySuspension` are never held:
  judged by what the activity contains (`Gate.exempt?/1`), not its type. The
  activity is read only when something is in effect, so the common case is one
  ETS lookup that finds nothing.

  The cache is empty when the gateway is not in this VM, and then nothing is
  held: when in doubt, deliver. A shared inbox and a personal inbox are not
  swapped for one another to get around a rest; the job goes where it was
  addressed.
  """
  @spec suspension_hold(map(), term(), DateTime.t(), Policy.t()) ::
          :go | {:snooze, pos_integer()}
  def suspension_hold(args, inbox_url, now, policy \\ Policy.default()) do
    case decide(args, inbox_url, now, policy) do
      {:snooze, _seconds} = held -> held
      :go -> settle(args, inbox_url)
    end
  end

  defp decide(args, inbox_url, now, policy) do
    case Cache.candidates(inbox_url) do
      [] ->
        :go

      notices ->
        case Gate.resting(inbox_url, now, notices, policy) do
          nil -> :go
          {resume, notice} -> hold(resume, notice, args, inbox_url, now, policy)
        end
    end
  end

  # A delivery that goes out gives back the place it held, if it held one
  # (and that, a delivery coming back from a rest, is what "resumed" counts).
  defp settle(args, inbox_url) do
    if Cache.release({args["activity_id"], inbox_url}) do
      :telemetry.execute([:sukhi_delivery, :suspension, :resumed], %{count: 1}, %{
        host: host(inbox_url)
      })
    end

    :go
  end

  defp hold(%DateTime{} = resume, notice, args, inbox_url, now, policy) do
    cond do
      Gate.exempt?(activity_json(args)) ->
        :go

      # A controller may not make us keep more than its share: when in doubt,
      # deliver. The place is counted the first time (the key is the delivery).
      Cache.reserve(notice.controller, {args["activity_id"], inbox_url}, policy.max_held_per_controller) ==
          :full ->
        :telemetry.execute([:sukhi_delivery, :suspension, :over_budget], %{count: 1}, %{
          host: host(inbox_url),
          controller: notice.controller
        })

        :go

      true ->
        wait = div(max(DateTime.diff(resume, now, :millisecond), 0) + 999, 1000)
        seconds = max(wait, 1) + :rand.uniform(policy.resume_jitter + 1) - 1

        :telemetry.execute(
          [:sukhi_delivery, :suspension, :held],
          %{count: 1, seconds: seconds},
          %{host: host(inbox_url)}
        )

        {:snooze, seconds}
    end
  end

  defp host(inbox_url), do: URI.parse(inbox_url).host

  # The activity as JSON, when the job carries it (every job the gateway
  # enqueues does). One we cannot read is not exempt; the delivery itself
  # will read it again.
  defp activity_json(%{"raw_json" => %{} = json}), do: json
  defp activity_json(_args), do: nil

  defp do_deliver(job, args, activity_id, inbox_url) do
    if SukhiShared.UrlGuard.safe?(inbox_url) do
      deliver_to(job, args, activity_id, inbox_url)
    else
      # The inbox resolved to a non-public / non-https target — an SSRF
      # attempt (attacker-controlled actor inbox or note id). Cancel the
      # job so it doesn't retry against the internal host.
      require Logger
      Logger.warning("delivery: refusing SSRF-unsafe inbox #{inspect(inbox_url)}")
      {:cancel, "blocked egress host"}
    end
  end

  @doc """
  One HTTP-signed POST of `json` to `url`, as `actor_uri`, with the
  double-knock over the signature spec. Returns the raw `Req` result. This
  is the one place a signed request leaves the delivery node, so anything
  that is not an activity (the Pull Federation notification) goes through
  here too instead of growing its own signing.
  """
  @spec post_signed(String.t(), String.t() | nil, String.t()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def post_signed(url, actor_uri, json) do
    host = url |> URI.parse() |> Map.get(:host)

    deliver_with_knock(
      url,
      actor_uri,
      json,
      %{"content-type" => "application/activity+json"},
      host,
      SigSpec.spec_for(host)
    )
  end

  defp deliver_to(job, args, activity_id, inbox_url) do
    {body, actor_uri} = resolve_body_and_actor(args)

    static_headers =
      %{"content-type" => "application/activity+json"}
      |> Map.merge(resolve_sync_headers(args, actor_uri))

    host = inbox_url |> URI.parse() |> Map.get(:host)
    spec = SigSpec.spec_for(host)

    inbox_url
    |> deliver_with_knock(actor_uri, body, static_headers, host, spec)
    |> tap(&pass_on_suspension_hint(&1, inbox_url))
    |> handle_result(job, body, activity_id, inbox_url, actor_uri)
  end

  @doc """
  FEP-f799: if the response to a delivery points at a suspension notice
  (`Link: <…>; rel="https://w3id.org/fep/f799#deliverySuspension"`), hand the
  address to the gateway, which fetches it and judges it like any notice.

  Any response can carry it, whatever its status. It is only a pointer: it
  changes nothing here, and the delivery that is happening carries on as it
  would have. Jobs are unique by address for ten minutes, so a server that
  says it on every answer is fetched once, not once per delivery. Returns
  `:ok` or `:none`; it never raises.
  """
  @spec pass_on_suspension_hint(term(), String.t()) :: :ok | :none
  def pass_on_suspension_hint({:ok, %{headers: headers}}, inbox_url) do
    case Hint.notice_url(headers, inbox_url) do
      {:ok, url} -> enqueue_hint(url, inbox_url)
      :none -> :none
    end
  end

  def pass_on_suspension_hint(_result, _inbox_url), do: :none

  defp enqueue_hint(url, inbox_url) do
    Oban.insert(
      SukhiDelivery.Queue.gateway_oban(),
      Oban.Job.new(%{url: url, inbox_url: inbox_url},
        worker: @hint_worker,
        queue: @hint_queue,
        max_attempts: 3,
        unique: [period: @hint_unique_seconds, fields: [:worker, :args], keys: [:url]]
      )
    )

    :telemetry.execute([:sukhi_delivery, :suspension, :hint], %{count: 1}, %{
      host: URI.parse(inbox_url).host
    })

    :ok
  rescue
    # A pointer we could not pass on is a pointer lost; the delivery is not.
    error ->
      require Logger
      Logger.warning("suspension hint enqueue failed: #{inspect(error)}")
      :none
  end

  # Double-knock: POST with the spec we expect this host to want; if it
  # answers with a signature-rejection status (401/400), re-sign once
  # with the other spec. Whichever the host accepts is remembered, so
  # steady state is a single POST. Both specs rejected → not a spec
  # problem (key/clock/block) — return the first result, let Oban retry,
  # and learn nothing so we keep probing if the peer later recovers.
  defp deliver_with_knock(inbox_url, actor_uri, body, static_headers, host, spec) do
    knock_loop(host, spec, fn s ->
      signed_post(actor_uri, inbox_url, body, static_headers, s)
    end)
  end

  @doc false
  # Double-knock control flow, kept free of HTTP/signing so it is
  # testable with a fake poster. `poster` is
  # `(spec -> {:ok, %{status: integer}} | {:error, term})`. Send with
  # `spec`; on a signature-rejection status (`SigSpec.knock?/1`),
  # re-sign once with the other spec. Learn whichever spec the host
  # accepted; learn nothing if both are rejected, so the next delivery
  # keeps probing and a recovered peer is picked up.
  def knock_loop(host, spec, poster) do
    case poster.(spec) do
      {:ok, %{status: status}} = result ->
        if SigSpec.knock?(status) do
          knock_alt(host, spec, poster, result)
        else
          SigSpec.learn(host, spec)
          result
        end

      {:error, _reason} = result ->
        result
    end
  end

  defp knock_alt(host, spec, poster, first_result) do
    alt = SigSpec.alt(spec)

    require Logger
    Logger.info("delivery double-knock #{host}: #{spec} rejected, retrying #{alt}")

    case poster.(alt) do
      {:ok, %{status: status}} = alt_result ->
        if SigSpec.knock?(status) do
          first_result
        else
          SigSpec.learn(host, alt)
          alt_result
        end

      {:error, _reason} ->
        first_result
    end
  end

  defp signed_post(actor_uri, inbox_url, body, static_headers, spec) do
    headers =
      case sign_request(actor_uri, inbox_url, body, spec) do
        {:ok, sig_headers} -> Map.merge(static_headers, sig_headers)
        :skip -> static_headers
      end

    Req.post(inbox_url,
      body: body,
      headers: Enum.to_list(headers),
      finch: SukhiDelivery.Finch,
      receive_timeout: 30_000
    )
  end

  defp handle_result({:ok, %{status: status}}, _job, body, activity_id, inbox_url, actor_uri)
       when status in 200..299 do
    record_delivery(activity_id, inbox_url, "delivered")
    archive_outbound(body, activity_id, inbox_url, actor_uri, "delivered", status)
    :ok
  end

  defp handle_result({:ok, %{status: 410}}, _job, body, activity_id, inbox_url, actor_uri) do
    record_delivery(activity_id, inbox_url, "gone")
    archive_outbound(body, activity_id, inbox_url, actor_uri, "gone", 410)
    :ok
  end

  defp handle_result(
         {:ok, %{status: status, body: resp_body, headers: resp_headers}},
         job,
         body,
         activity_id,
         inbox_url,
         actor_uri
       ) do
    # 401/403 を踏み続けるとき何が原因か見えるように、サーバから返って
    # きた body と頭の数行を残す。長すぎたら切り詰める。
    # [[fedify-401-diagnostic]]
    body_str = resp_body |> to_string() |> String.slice(0, 400)

    require Logger

    Logger.warning(
      "delivery #{status} from #{inbox_url}: body=#{inspect(body_str)} headers=#{inspect(Enum.take(resp_headers, 8))}"
    )

    maybe_archive_failure(job, body, activity_id, inbox_url, actor_uri, status)
    {:error, "unexpected status #{status}"}
  end

  defp handle_result({:error, reason}, job, body, activity_id, inbox_url, actor_uri) do
    maybe_archive_failure(job, body, activity_id, inbox_url, actor_uri, nil)
    {:error, inspect(reason)}
  end

  # Keep the bytes we actually delivered. The body is content-addressed on
  # the gateway, so the same activity fanned out to many inboxes stores one
  # object; the index row is per (activity_id, inbox_url) with the outcome.
  # Enqueue is fire-and-forget — a failure here must never fail the delivery.
  defp archive_outbound(_body, nil, _inbox_url, _actor_uri, _status, _response_status), do: :ok

  defp archive_outbound(body, activity_id, inbox_url, actor_uri, status, response_status) do
    Oban.insert(
      SukhiDelivery.Queue.gateway_oban(),
      Oban.Job.new(
        %{
          body: body,
          activity_id: activity_id,
          inbox_url: inbox_url,
          actor_uri: actor_uri,
          status: status,
          response_status: response_status,
          delivered_at: DateTime.utc_now() |> DateTime.to_iso8601()
        },
        worker: @archive_worker,
        queue: @archive_queue
      )
    )

    :ok
  rescue
    # The delivery already happened — enqueueing the archive must never fail
    # it. In prod the row just lands on `outbound_archive` for the gateway to
    # run; this guards a transient DB hiccup. (It also covers test `:inline`,
    # where the gateway-only worker isn't loaded on the delivery node.)
    error ->
      require Logger
      Logger.warning("outbound archive enqueue failed: #{inspect(error)}")
      :ok
  end

  # A non-2xx / transport error is retried (returning {:error, _}), so only
  # archive it once, on the final attempt, as a "failed" record — audit cares
  # most about deliveries that never got through.
  defp maybe_archive_failure(
         %Oban.Job{attempt: attempt, max_attempts: max},
         body,
         activity_id,
         inbox_url,
         actor_uri,
         response_status
       )
       when attempt >= max do
    archive_outbound(body, activity_id, inbox_url, actor_uri, "failed", response_status)
  end

  defp maybe_archive_failure(_job, _body, _activity_id, _inbox_url, _actor_uri, _response_status),
    do: :ok

  defp resolve_body_and_actor(%{"object_id" => id}) do
    object = Repo.get!(Object, id)
    {JSON.encode!(object.raw_json), object.actor_id}
  end

  defp resolve_body_and_actor(%{"raw_json" => raw_json, "actor_uri" => actor_uri}) do
    {JSON.encode!(raw_json), actor_uri}
  end

  defp resolve_body_and_actor(%{"raw_json" => raw_json}) do
    {JSON.encode!(raw_json), nil}
  end

  defp resolve_sync_headers(%{"sync_header" => value}, _actor_uri) when is_binary(value) do
    %{"Collection-Synchronization" => value}
  end

  defp resolve_sync_headers(%{"sync_header" => nil}, _actor_uri), do: %{}

  defp resolve_sync_headers(_args, nil), do: %{}

  defp resolve_sync_headers(_args, actor_uri) do
    case FollowersSync.header_value(actor_uri) do
      nil -> %{}
      value -> %{"Collection-Synchronization" => value}
    end
  end

  defp sign_request(nil, _inbox, _body, _spec), do: :skip

  defp sign_request(actor_uri, inbox_url, body, spec) do
    case SukhiDelivery.Keys.http_private_jwk(actor_uri) do
      nil ->
        :skip

      jwk ->
        key_id = SukhiShared.Keys.main_key_id(actor_uri)

        with {:ok, private_key} <- JWK.private_key(jwk) do
          {:ok, HttpSignature.sign_post(inbox_url, body, private_key, key_id, spec: spec)}
        else
          _ -> :skip
        end
    end
  end

  defp already_delivered?(nil, _inbox_url), do: false

  defp already_delivered?(activity_id, inbox_url) do
    QueueRepo.exists?(
      from(r in DeliveryReceipt,
        where:
          r.activity_id == ^activity_id and r.inbox_url == ^inbox_url and
            r.status == "delivered"
      )
    )
  end

  defp record_delivery(nil, _inbox_url, _status), do: :ok

  defp record_delivery(activity_id, inbox_url, status) do
    %DeliveryReceipt{}
    |> DeliveryReceipt.changeset(%{
      activity_id: activity_id,
      inbox_url: inbox_url,
      status: status,
      delivered_at: DateTime.utc_now()
    })
    |> QueueRepo.insert(on_conflict: :nothing)

    :ok
  end
end
