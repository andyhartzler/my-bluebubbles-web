// sentry-log-relay: forwards Supabase platform-level failures to Sentry.
// Runs every 5 minutes via pg_cron (x-cron-secret auth, vault-stored).
// Categories: auth failures, storage errors, API 5xx, 429s/traffic bursts, postgres errors.
// Also: a 6-hourly digest of every edge function's runtime error logs, sent to
// the supabase-edge Sentry project (see EDGE FUNCTION DIGEST below).
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const PROJECT_REF = "faajpcarasilbfndzkmd";
// The ClickHouse-backed unified logs endpoint. Its predecessor, logs.all
// (BigQuery dialect, one table per source), was removed on 2026-09-23 and
// answers 410 Gone. Every source is now a row in one `logs` table, filtered by
// the `source` column, with nested fields flattened into the `log_attributes`
// map under dotted keys. SQL must be ClickHouse dialect and must name its
// columns: `select *` is rejected.
const MGMT_BASE = `https://api.supabase.com/v1/projects/${PROJECT_REF}/analytics/endpoints/logs`;

const CRON_SECRET = Deno.env.get("RELAY_CRON_SECRET") ?? "";
const MGMT_TOKEN = Deno.env.get("MGMT_API_TOKEN") ?? "";
const SENTRY_DSN = Deno.env.get("SENTRY_DSN_PLATFORM") ?? "";
const BURST_THRESHOLD = Number(Deno.env.get("BURST_THRESHOLD") ?? "5000");
// A DSN is a public client key, not a credential: it can only submit events.
// The fallback is the supabase-edge project's default key, so the digest still
// lands when the SENTRY_DSN_EDGE secret is absent.
const SENTRY_DSN_EDGE = Deno.env.get("SENTRY_DSN_EDGE") ||
  "https://0f72da8e3bfd690d29e7bd2f9f4cdaac@o4511748765253632.ingest.us.sentry.io/4511749746327552";

interface EdgeRow {
  ts: string;
  method: string;
  path: string;
  status: number;
  ip: string | null;
}
interface PgRow {
  ts: string;
  sev: string;
  msg: string;
  // postgres_logs metadata.parsed.application_name. Null for anything the
  // postmaster raises before a session exists, which is every connection probe.
  app: string | null;
}

function dsnParts(dsn: string) {
  const u = new URL(dsn);
  return {
    key: u.username,
    host: u.host,
    projectId: u.pathname.replace("/", ""),
  };
}

async function sendSentryEvent(opts: {
  message: string;
  level: "error" | "warning" | "info";
  fingerprint: string[];
  tags: Record<string, string>;
  extra: Record<string, unknown>;
  // Defaults to the supabase-platform project.
  dsn?: string;
  source?: string;
}): Promise<string | null> {
  const { key, host, projectId } = dsnParts(opts.dsn ?? SENTRY_DSN);
  const eventId = crypto.randomUUID().replace(/-/g, "");
  const now = new Date().toISOString();
  const event = {
    event_id: eventId,
    timestamp: now,
    platform: "other",
    level: opts.level,
    logger: "sentry-log-relay",
    message: opts.message,
    fingerprint: opts.fingerprint,
    tags: { source: opts.source ?? "supabase-platform-logs", ...opts.tags },
    extra: opts.extra,
    server_name: `supabase/${PROJECT_REF}`,
  };
  const body =
    JSON.stringify({ event_id: eventId, sent_at: now }) + "\n" +
    JSON.stringify({ type: "event" }) + "\n" +
    JSON.stringify(event);
  const res = await fetch(`https://${host}/api/${projectId}/envelope/`, {
    method: "POST",
    headers: {
      "Content-Type": "application/x-sentry-envelope",
      "X-Sentry-Auth":
        `Sentry sentry_key=${key}, sentry_version=7, sentry_client=sentry-log-relay/1.0`,
    },
    body,
  });
  if (!res.ok) {
    console.error("sentry ingest failed", res.status, await res.text());
    return null;
  }
  return eventId;
}

// The management API fronts the logs endpoint behind a CDN that intermittently
// answers 5xx with an HTML error page, and throttles bursts with 429. Retry
// both, and network-level failures, before giving up on the window.
const LOGS_QUERY_ATTEMPTS = 3;
const LOGS_RETRY_BASE_MS = 750;
// A throttle clears on its own clock rather than on ours, so a 429 waits
// longer than the 5xx backoff and honours the wait the server names. The
// floor stops a zero or already elapsed Retry-After from becoming an instant
// retry into the same throttle; the cap stops a long one from parking the run
// into the next 5 minute cron tick.
const THROTTLE_MIN_MS = 5_000;
const THROTTLE_CAP_MS = 30_000;

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// Retry-After is either a seconds count or an HTTP date. Returns null when the
// header is absent or unparseable, so the caller can apply its own floor.
function parseRetryAfter(header: string | null): number | null {
  if (!header) return null;
  const seconds = Number(header);
  if (Number.isFinite(seconds)) return seconds * 1000;
  const until = Date.parse(header);
  if (Number.isNaN(until)) return null;
  return until - Date.now();
}

function throttleDelayMs(res: Response): number {
  const requested = parseRetryAfter(res.headers.get("retry-after"));
  return Math.min(Math.max(requested ?? 0, THROTTLE_MIN_MS), THROTTLE_CAP_MS);
}

// Carries the upstream body out of band so it stays out of the error message.
// The message is the Sentry issue title, so it has to stay stable and short;
// the body goes in extra, where a 300-line HTML page is harmless.
class LogsQueryError extends Error {
  readonly status: number;
  readonly body: string;
  constructor(status: number, attempts: number, body: string) {
    super(`logs query failed ${status} after ${attempts} attempt(s)`);
    this.name = "LogsQueryError";
    this.status = status;
    this.body = body;
  }
}

async function queryLogs<T>(sql: string, startIso: string, endIso: string): Promise<T[]> {
  const url = `${MGMT_BASE}?iso_timestamp_start=${encodeURIComponent(startIso)}` +
    `&iso_timestamp_end=${encodeURIComponent(endIso)}&sql=${encodeURIComponent(sql)}`;

  for (let attempt = 1; ; attempt++) {
    const last = attempt >= LOGS_QUERY_ATTEMPTS;
    let res: Response;
    try {
      res = await fetch(url, { headers: { Authorization: `Bearer ${MGMT_TOKEN}` } });
    } catch (e) {
      if (last) throw new LogsQueryError(0, attempt, String(e));
      await sleep(LOGS_RETRY_BASE_MS * attempt);
      continue;
    }
    if (res.ok) {
      const data = await res.json();
      // A rejected query (bad column, bad dialect) still answers 200, with
      // the reason in `error` and no `result`. Reading only `result` would
      // turn every broken query into a silently empty window.
      if (data.error) {
        throw new Error(`logs query rejected: ${String(data.error).slice(0, 200)}`);
      }
      return (data.result ?? []) as T[];
    }
    // Body must be consumed either way so the connection is not left open.
    const body = (await res.text()).slice(0, 300);
    // 429 is a throttle: the identical request succeeds once the window
    // clears. Every other 4xx is a bad token or a bad query, where retrying
    // cannot change the answer.
    const retryable = res.status >= 500 || res.status === 429;
    if (!retryable || last) throw new LogsQueryError(res.status, attempt, body);
    // A 5xx is a transient CDN fault, and the linear backoff already suits it.
    // A 429 is a throttle with its own window, so wait as the server asks.
    await sleep(
      res.status === 429 ? throttleDelayMs(res) : LOGS_RETRY_BASE_MS * attempt,
    );
  }
}

// Connection probes against the public direct-connect endpoint on 5432.
//
// Every shape below is raised by the postmaster BEFORE authentication
// completes, so no statement of ours can produce one: there is no session, no
// transaction and no query behind them. They are unattributable from here by
// construction, because the rollup carries no client address (the dashboard
// log explorer keeps the unscrubbed line, and that is where the attribution
// question has to be settled). Reporting them one Sentry event per five minute
// window bought nothing and cost about 40 percent of this issue's volume.
//
// Suppressed rather than deleted: the count still rides along on any event that
// does fire, and a burst above the threshold gets its own fingerprint, so a
// genuine escalation stays visible while the routine drip stops paying rent.
// The real remediation is network restrictions or dropping the direct-connect
// endpoint for the pooler, which is infrastructure and not a code change.
const PROBE_PATTERNS: readonly RegExp[] = [
  /^password authentication failed for user/,
  /^unsupported frontend protocol /,
  /^no PostgreSQL user name specified in startup packet/,
  /^expected SASL response/,
  /^canceling authentication due to timeout/,
];

// Sized against observed history: routine probe windows carry 1 to 6 lines,
// while the anomalous ones on record carry 7, 14 and 24. This lets those three
// through and stops the drip.
const PROBE_BURST_THRESHOLD = 20;

// A single 429 in a five minute window is not an incident, and firing on one is
// the "alarm on a single observation" mistake this relay has already made twice
// elsewhere. Supabase's own limiters are PER USER: the OTP limiter answers 429
// when one member asks for a second login code too quickly, and the CRM shows
// that member "you can only request this after N seconds", which is the system
// working. SUPABASE-PLATFORM-2 exists entirely because of that. Both events it
// has ever produced carried count_429 = 1, and its last one, 2026-07-31 20:35,
// was one 429 out of 53 requests, from one member retrying a login code. It
// paired with a client-side FLUTTER-2 event 68 seconds earlier, so one person
// mistyping a code opened error-level issues in two projects.
//
// A real rate-limiting incident is a SUSTAINED refusal rate: an attack, a
// runaway client, or a platform limit we are genuinely up against. Ten refusals
// inside one five minute window is that; one is a person. Nothing is lost below
// the floor either way, because count_429, top_429_ips and top_429_paths still
// ride along on any traffic event the burst branch fires, and http_429 is in
// the run summary on every run regardless.
const RATE_LIMIT_THRESHOLD = 10;

// The severity guard matters. These strings are only ever FATAL when the
// postmaster raises them, so requiring FATAL means an ERROR level line that
// merely quotes one (a RAISE, a probe harness, an application log) is never
// silently dropped.
function isConnectionProbe(r: PgRow): boolean {
  return r.sev === "FATAL" && PROBE_PATTERNS.some((re) => re.test(r.msg));
}

// Statements typed by an operator through the Supabase Management API.
//
// SUPPRESSION BY application_name WAS REMOVED. DO NOT REINTRODUCE IT.
//
// An earlier revision of this file dropped ERROR rows whose application_name was
// `mgmt-api`, on the reasoning that the Supabase Management API query endpoint
// requires a personal access token, so only an operator could appear under that
// name, and an operator has already seen the error synchronously as the HTTP
// response to their own statement.
//
// Every sentence of that is true about who LEGITIMATELY uses the name. None of it
// is true about who can CLAIM it, and that is the only question that matters for a
// suppression rule.
//
// application_name is a client-supplied connection parameter. It is self-asserted
// and never authenticated. Any session can simply say
//   SET application_name = 'mgmt-api';
// and Postgres records it. Verified on this database, not reasoned about: an
// ordinary session issued exactly that statement and current_setting read the new
// value straight back.
//
// So the rule handed any client a one-line switch for turning off its own error
// reporting. That inverts the purpose of the relay. The population most motivated
// to set it is exactly the population the relay exists to surface.
//
// This is not hypothetical on this project. AGENTS.md records that port 5432 is
// reachable from the open internet and is actively probed, and this repo is public
// and has published both the `postgres` superuser password and a live service_role
// key in its history. Neither has been rotated yet. An attacker holding either one
// could open a direct session, name itself `mgmt-api`, and enumerate the schema
// with every resulting ERROR line invisible in Sentry.
//
// Weigh what the rule bought against that. It removed 18 of 155 non-probe lines on
// 2026-08-11. The reporting saving is real and small. The detection loss is
// unbounded, because it is silent and it is chosen by the attacker rather than by
// us. That trade is not close.
//
// The attribution the same change added is KEPT, in the `by_app` tally below, and
// it is pure gain. Recording which application_name a row arrived under tells a
// reader what was previously only inferred from message shape and timing. Labelling
// a row is safe precisely because a reader can weigh a self-asserted label; dropping
// the row on the strength of one is not, because then there is nothing left to weigh.
//
// If operator SQL noise ever needs reducing again, filter on something the client
// cannot choose. The authenticated role, the client address, or a Sentry-side
// inbound filter are all candidates. Never the client's own label for itself.

// Storage statuses that describe the CALLER rather than storage health.
//
// 404 was always excluded here. 400 belongs with it and had not been, which is
// the whole of SUPABASE-PLATFORM-4: Supabase Storage answers 400, not 404, for
// an object or bucket that does not exist, a keyless path, a malformed list
// body, and a public-path read of a bucket that is deliberately private. All
// four mean the request could not be served as asked, and none of them says
// anything about storage working.
//
// Every one of the 18 events that group carried between 2026-07-25 and
// 2026-08-11 was a 400 of exactly that kind, from four different source
// addresses including two datacenter ranges, with 0 users impacted and not one
// upload or download among them. Twenty-nine triage sections in AGENTS.md
// carry this group and not one of them found anything to fix. An error-level
// event every five minutes for traffic we neither emit nor control is not a
// signal.
//
// What still reports: 401 and 403, which is an authenticated caller being
// refused and therefore the RLS-regression case worth waking up for, plus 409,
// 413, 429 and every 5xx. Storage breaking does not answer 400.
//
// A user-facing failure keeps a better reporting path than this one anyway:
// the CRM's own Sentry project captures the failed request with a stack trace
// and a session, where this rollup has attributed 0 users in its entire life.
const STORAGE_CALLER_ERRORS = new Set([400, 404]);

function tally<T>(rows: T[], keyFn: (r: T) => string, cap = 10): Record<string, number> {
  const counts: Record<string, number> = {};
  for (const r of rows) {
    const k = keyFn(r);
    counts[k] = (counts[k] ?? 0) + 1;
  }
  return Object.fromEntries(
    Object.entries(counts).sort((a, b) => b[1] - a[1]).slice(0, cap),
  );
}

// Collapse volatile path segments (uuids, numeric ids, object names) for grouping
function pathGroup(path: string): string {
  return path
    .split("?")[0]
    .replace(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi, ":id")
    .replace(/\/\d+(\/|$)/g, "/:n$1")
    .split("/").slice(0, 5).join("/");
}

// EDGE FUNCTION DIGEST
//
// Only nine of the project's ~150 edge functions import _shared/sentry.ts, so
// a function that catches its own failure and logs it with console.error never
// reaches Sentry at all. On 2026-12-09 that hid 287 "BB connectivity check
// failed" lines and a Plaid "UNAUTHORIZED_ENVIRONMENT" sync failure. A crash
// that answers 5xx is already covered above at the gateway; this covers the
// handled failures, plus isolates the runtime shut down for a resource limit.
//
// It reads the function_logs source, so it reaches every function without
// redeploying any of them.
//
// Cadence is deliberately slow. The org's error quota ran out mid-November and
// Sentry dropped every error from every project for about two weeks, so this
// sends at most one event per function and message shape per six-hour block,
// and at most FN_DIGEST_MAX_EVENTS per block, the noisiest first.
//
// No state is needed: relay windows are contiguous, so exactly one run's
// window contains each block boundary, and that run reports the block that just
// closed.
const FN_DIGEST_HOURS = 6;
const FN_DIGEST_MAX_EVENTS = 15;
// Shutdown reasons that are the runtime working normally rather than a limit.
const BENIGN_SHUTDOWNS = ["EarlyDrop", "TerminationRequested", "EventLoopCompleted"];
// Its own failures already report as relay-failure in supabase-platform.
const DIGEST_SKIP_SLUGS = new Set(["sentry-log-relay"]);

interface FnLogRow {
  ts: string;
  fid: string;
  et: string;
  reason: string | null;
  msg: string;
}

function digestBlockFor(start: Date, end: Date): { start: Date; end: Date } | null {
  const ms = FN_DIGEST_HOURS * 3_600_000;
  const boundary = Math.floor(end.getTime() / ms) * ms;
  // The window is (start, end]. A boundary equal to start belonged to the
  // previous run, whose end it was.
  if (boundary <= start.getTime()) return null;
  return { start: new Date(boundary - ms), end: new Date(boundary) };
}

async function functionSlugs(): Promise<Map<string, string>> {
  const map = new Map<string, string>();
  try {
    const res = await fetch(`https://api.supabase.com/v1/projects/${PROJECT_REF}/functions`, {
      headers: { Authorization: `Bearer ${MGMT_TOKEN}` },
    });
    if (!res.ok) {
      console.error("function list failed", res.status, (await res.text()).slice(0, 200));
      return map;
    }
    for (const f of (await res.json()) as { id: string; slug: string }[]) map.set(f.id, f.slug);
  } catch (e) {
    console.error("function list failed", String(e));
  }
  return map;
}

async function reportFunctionDigest(block: { start: Date; end: Date }): Promise<string[]> {
  const FN_SQL = `
    select toString(timestamp) as ts,
           log_attributes['function_id'] as fid,
           log_attributes['event_type'] as et,
           nullIf(log_attributes['reason'], '') as reason,
           event_message as msg
    from logs
    where source = 'function_logs'
      and (log_attributes['level'] = 'error'
           or (log_attributes['event_type'] = 'Shutdown'
               and log_attributes['reason'] != ''
               and log_attributes['reason'] not in (${BENIGN_SHUTDOWNS.map((r) => `'${r}'`).join(",")})))
    order by timestamp
    limit 5000`;
  const rows = await queryLogs<FnLogRow>(FN_SQL, block.start.toISOString(), block.end.toISOString());
  if (rows.length === 0) return [];

  const slugs = await functionSlugs();
  const shape = (r: FnLogRow) =>
    r.et === "Shutdown"
      ? `isolate shut down: ${r.reason}`
      : (r.msg.split("\n")[0] ?? "").replace(/"[^"]*"/g, '"?"').replace(/\d+/g, "N").trim()
        .slice(0, 120);

  const groups = new Map<string, { slug: string; shape: string; rows: FnLogRow[] }>();
  for (const r of rows) {
    const slug = slugs.get(r.fid) ?? r.fid;
    if (DIGEST_SKIP_SLUGS.has(slug)) continue;
    const s = shape(r);
    const k = `${slug}\u0000${s}`;
    const g = groups.get(k) ?? { slug, shape: s, rows: [] };
    g.rows.push(r);
    groups.set(k, g);
  }
  const ranked = [...groups.values()].sort((a, b) => b.rows.length - a.rows.length);
  const sendable = ranked.slice(0, FN_DIGEST_MAX_EVENTS);
  const omitted = ranked.slice(FN_DIGEST_MAX_EVENTS).map((g) => `${g.slug}: ${g.shape} (${g.rows.length})`);

  const sent: string[] = [];
  for (const g of sendable) {
    const isLimit = g.rows[0].et === "Shutdown";
    const id = await sendSentryEvent({
      dsn: SENTRY_DSN_EDGE,
      source: "supabase-function-logs",
      message: `${g.slug}: ${g.shape}`.slice(0, 200),
      level: isLimit ? "error" : "warning",
      fingerprint: ["supabase-edge", "function-log", g.slug, g.shape],
      tags: { category: "edge-function-logs", function: g.slug },
      extra: {
        count: g.rows.length,
        first_seen: g.rows[0].ts,
        last_seen: g.rows[g.rows.length - 1].ts,
        samples: g.rows.slice(0, 3).map((r) => r.msg.slice(0, 600)),
        digest_start: block.start.toISOString(),
        digest_end: block.end.toISOString(),
        groups_in_block: ranked.length,
        // Shapes past the cap, so nothing is invisible even when it is not sent.
        groups_omitted: omitted.slice(0, 20),
      },
    });
    if (id) sent.push(`edge-fn:${g.slug}:${id}`);
  }
  return sent;
}

Deno.serve(async (req: Request) => {
  if (req.headers.get("x-cron-secret") !== CRON_SECRET || !CRON_SECRET) {
    return new Response(JSON.stringify({ error: "unauthorized" }), {
      status: 401,
      headers: { "Content-Type": "application/json" },
    });
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );

  try {
    // Window: [last watermark, now - 60s ingestion lag], capped at 60 min after downtime
    const { data: state, error: stateErr } = await supabase
      .from("sentry_log_relay_state").select("last_end").eq("id", 1).single();
    if (stateErr) throw new Error(`state read failed: ${stateErr.message}`);

    const start = new Date(state.last_end);
    const maxEnd = new Date(Date.now() - 60_000);
    const cappedEnd = new Date(Math.min(maxEnd.getTime(), start.getTime() + 3_600_000));
    if (cappedEnd <= start) {
      return new Response(JSON.stringify({ skipped: "window not ready" }), { status: 200 });
    }
    const startIso = start.toISOString();
    const endIso = cappedEnd.toISOString();

    // A missing map key reads as '', hence nullIf where the row type is nullable.
    // edge_logs no longer carries x_real_ip; cf_connecting_ip is the client.
    const EDGE_SQL = `
      select toString(timestamp) as ts,
             log_attributes['request.method'] as method,
             log_attributes['request.path'] as path,
             toInt32OrZero(log_attributes['response.status_code']) as status,
             nullIf(log_attributes['request.headers.cf_connecting_ip'], '') as ip
      from logs
      where source = 'edge_logs'
        and toInt32OrZero(log_attributes['response.status_code']) >= 400
      limit 1000`;
    const TOTAL_SQL = `select count() as total from logs where source = 'edge_logs'`;
    const PG_SQL = `
      select toString(timestamp) as ts,
             log_attributes['parsed.error_severity'] as sev,
             event_message as msg,
             nullIf(log_attributes['parsed.application_name'], '') as app
      from logs
      where source = 'postgres_logs'
        and log_attributes['parsed.error_severity'] in ('ERROR','FATAL','PANIC')
      limit 200`;

    const [edgeRows, totalRows, pgRows] = await Promise.all([
      queryLogs<EdgeRow>(EDGE_SQL, startIso, endIso),
      queryLogs<{ total: number }>(TOTAL_SQL, startIso, endIso),
      queryLogs<PgRow>(PG_SQL, startIso, endIso).catch((e) => {
        console.error("postgres_logs query failed (non-fatal):", e.message);
        return [] as PgRow[];
      }),
    ]);
    const totalRequests = totalRows[0]?.total ?? 0;

    const authFails = edgeRows.filter((r) =>
      r.path.startsWith("/auth/v1/token") && [400, 401, 403].includes(r.status)
    );
    const storageErrs = edgeRows.filter((r) =>
      r.path.startsWith("/storage/v1") && r.status >= 400 &&
      !STORAGE_CALLER_ERRORS.has(r.status)
    );
    const any5xx = edgeRows.filter((r) => r.status >= 500);
    const tooMany = edgeRows.filter((r) => r.status === 429);

    const windowTag = { window_start: startIso, window_end: endIso };
    const sent: string[] = [];

    if (authFails.length > 0) {
      const byIp = tally(authFails, (r) => r.ip ?? "unknown");
      const id = await sendSentryEvent({
        message: `Auth failures: ${authFails.length} failed sign-in/token attempts`,
        level: authFails.length >= 20 ? "error" : "warning",
        fingerprint: ["supabase-platform", "auth-failures"],
        tags: { category: "auth" },
        extra: { count: authFails.length, top_ips: byIp, sample: authFails.slice(0, 5), ...windowTag },
      });
      if (id) sent.push(`auth-failures:${id}`);
    }

    if (storageErrs.length > 0) {
      const storageByStatus = tally(storageErrs, (r) => String(r.status));
      const storageByPath = tally(storageErrs, (r) => `${r.method} ${pathGroup(r.path)}`);
      // The old title asserted "(uploads/downloads)" unconditionally, and not
      // one of the 18 events it produced was either. Lead with the dominant
      // status and path shape instead, the way the postgres title already
      // does. Grouping is unaffected: the fingerprint is explicit and does not
      // read the title, so this stays SUPABASE-PLATFORM-4 rather than opening
      // a new issue.
      const topShape =
        `${Object.keys(storageByStatus)[0] ?? "?"} ${Object.keys(storageByPath)[0] ?? "?"}`;
      const id = await sendSentryEvent({
        message: `Storage errors: ${storageErrs.length} failed storage requests - ${topShape}`,
        level: "error",
        fingerprint: ["supabase-platform", "storage-errors"],
        tags: { category: "storage" },
        extra: {
          count: storageErrs.length,
          by_status: storageByStatus,
          by_path: storageByPath,
          sample: storageErrs.slice(0, 5),
          ...windowTag,
        },
      });
      if (id) sent.push(`storage-errors:${id}`);
    }

    if (any5xx.length > 0) {
      const id = await sendSentryEvent({
        message: `API 5xx: ${any5xx.length} server errors at the gateway`,
        level: "error",
        fingerprint: ["supabase-platform", "api-5xx"],
        tags: { category: "api-5xx" },
        extra: {
          count: any5xx.length,
          by_path: tally(any5xx, (r) => `${r.method} ${pathGroup(r.path)}`),
          by_status: tally(any5xx, (r) => String(r.status)),
          sample: any5xx.slice(0, 5),
          ...windowTag,
        },
      });
      if (id) sent.push(`api-5xx:${id}`);
    }

    const rateLimited = tooMany.length >= RATE_LIMIT_THRESHOLD;
    if (rateLimited || totalRequests > BURST_THRESHOLD) {
      const id = await sendSentryEvent({
        message: rateLimited
          ? `Rate limiting: ${tooMany.length} requests hit 429 (total ${totalRequests} reqs in window)`
          : `Traffic burst: ${totalRequests} requests in window (threshold ${BURST_THRESHOLD})`,
        level: "warning",
        fingerprint: ["supabase-platform", "traffic-burst"],
        tags: { category: "traffic" },
        extra: {
          total_requests: totalRequests,
          count_429: tooMany.length,
          top_429_ips: tally(tooMany, (r) => r.ip ?? "unknown"),
          top_429_paths: tally(tooMany, (r) => pathGroup(r.path)),
          ...windowTag,
        },
      });
      if (id) sent.push(`traffic:${id}`);
    }

    // Normalize messages for grouping (strip volatile literals)
    const norm = (m: string) =>
      m.replace(/"[^"]*"/g, '"?"').replace(/\d+/g, "N").slice(0, 160);

    const probeRows = pgRows.filter(isConnectionProbe);
    // Every non-probe row is reported. Operator sessions are no longer split out
    // and dropped; see the note on OPERATOR_APPS above for why that rule was
    // removed and must not come back. isConnectionProbe stays, because it keys on
    // the postmaster's own message text for a pre-authentication connection, which
    // no client can author.
    const appRows = pgRows.filter((r) => !isConnectionProbe(r));

    if (appRows.length > 0) {
      const byMessage = tally(appRows, (r) => norm(r.msg), 15);
      const fatal = appRows.some((r) => r.sev === "FATAL" || r.sev === "PANIC");
      // The title used to be a count and a severity flag, so two events with
      // identical titles routinely carried completely different errors and the
      // group could not be decomposed without opening every event. Lead with
      // the dominant shape instead. Grouping is unaffected: the fingerprint is
      // explicit and does not read the title.
      const topShape = (Object.keys(byMessage)[0] ?? "unknown").slice(0, 80);
      const id = await sendSentryEvent({
        message:
          `Postgres errors: ${appRows.length} (${fatal ? "includes FATAL" : "ERROR level"}) - ${topShape}`,
        level: fatal ? "error" : "warning",
        fingerprint: ["supabase-platform", "postgres-errors"],
        tags: { category: "postgres" },
        extra: {
          count: appRows.length,
          by_message: byMessage,
          by_severity: tally(appRows, (r) => r.sev),
          // Who ran the statement. Forty triage passes over this group inferred
          // that from message shape, aliases and burst timing and said each time
          // that it was an inference; this is the field that settles it, so read
          // it before reaching for any of that.
          by_app: tally(appRows, (r) => r.app ?? "none"),
          sample: appRows.slice(0, 5),
          // Carried even when zero, so a reader can tell "none in this window"
          // from "this build does not know about them".
          probes_suppressed: probeRows.length,
          ...windowTag,
        },
      });
      if (id) sent.push(`postgres:${id}`);
    }

    // Its own fingerprint, so an escalation never lands back in the catch-all.
    if (probeRows.length >= PROBE_BURST_THRESHOLD) {
      const id = await sendSentryEvent({
        message: `Connection probes: ${probeRows.length} rejected pre-auth connections in window`,
        level: "warning",
        fingerprint: ["supabase-platform", "connection-probes"],
        tags: { category: "postgres-probes" },
        extra: {
          count: probeRows.length,
          by_message: tally(probeRows, (r) => norm(r.msg), 15),
          sample: probeRows.slice(0, 5),
          ...windowTag,
        },
      });
      if (id) sent.push(`probes:${id}`);
    }

    // Runs before the watermark moves, but a failure here never holds the
    // watermark back: the platform categories above have already been sent.
    let edgeDigest: string | { error: string } | null = null;
    const block = digestBlockFor(start, cappedEnd);
    if (block) {
      try {
        const ids = await reportFunctionDigest(block);
        sent.push(...ids);
        edgeDigest = `${block.start.toISOString()}..${block.end.toISOString()}`;
      } catch (e) {
        const reason = e instanceof Error ? e.message : String(e);
        console.error("edge function digest failed (non-fatal):", reason);
        edgeDigest = { error: reason.slice(0, 200) };
      }
    }

    const { error: updErr } = await supabase
      .from("sentry_log_relay_state")
      .update({ last_end: endIso })
      .eq("id", 1);
    if (updErr) throw new Error(`watermark update failed: ${updErr.message}`);

    const summary = {
      window: { start: startIso, end: endIso },
      total_requests: totalRequests,
      counts: {
        auth_failures: authFails.length,
        storage_errors: storageErrs.length,
        api_5xx: any5xx.length,
        http_429: tooMany.length,
        postgres_errors: appRows.length,
        // A window whose postgres rows are ALL connection probes sends no event,
        // so this count rides only here and the runtime log is the record.
        connection_probes: probeRows.length,
      },
      sentry_events: sent,
      edge_function_digest: edgeDigest,
    };
    console.log("relay summary", JSON.stringify(summary));
    return new Response(JSON.stringify(summary), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  } catch (err) {
    console.error("sentry-log-relay failed:", err);
    // Report the relay's own failure so a broken relay is not silent
    try {
      const reason = err instanceof Error ? err.message : String(err);
      await sendSentryEvent({
        message: `sentry-log-relay failure: ${reason.slice(0, 300)}`,
        level: "error",
        fingerprint: ["supabase-platform", "relay-failure"],
        tags: { category: "relay-internal" },
        extra: {
          error: String(err),
          ...(err instanceof LogsQueryError
            ? { upstream_status: err.status, upstream_body: err.body }
            : {}),
        },
      });
    } catch (_) { /* last resort: runtime logs only */ }
    // Detail belongs in Sentry, not in the response body.
    return new Response(JSON.stringify({ error: "relay run failed" }), {
      status: 500,
      headers: { "Content-Type": "application/json" },
    });
  }
});
