// Plaid Integration Edge Function
// Handles: link token creation, token exchange, transaction sync
//
// Environment variables are set via Supabase Dashboard → Edge Functions → Secrets:
//   PLAID_CLIENT_ID, PLAID_SECRET, PLAID_ENV

import { serve as stdServe } from "https://deno.land/std@0.168.0/http/server.ts";
import { withSentry } from "../_shared/sentry.ts";
import { handleCors } from "../_shared/cors.ts";
// Sentry-wrapped serve: errors + 5xx responses report to supabase-edge project.
const serve = (h: (req: Request) => Promise<Response> | Response) => stdServe(withSentry("plaid", h));
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.0";

const PLAID_CLIENT_ID = Deno.env.get("PLAID_CLIENT_ID") ?? "";
const PLAID_SECRET = Deno.env.get("PLAID_SECRET") ?? "";
const PLAID_ENV = Deno.env.get("PLAID_ENV") ?? "production";
const PLAID_BASE_URL =
  PLAID_ENV === "production"
    ? "https://production.plaid.com"
    : PLAID_ENV === "development"
    ? "https://development.plaid.com"
    : "https://sandbox.plaid.com";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SUPABASE_ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SUPABASE_SERVICE_ROLE_KEY =
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

const corsHeaders = {
  "Access-Control-Allow-Origin": "https://moyd.app",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-cron-secret, sentry-trace, baggage",
};

// ── Auth helper: validate user JWT + require executive_committee membership ──
// This fn handles high-stakes finance paths (Plaid tokens, MEC reports) so we
// keep a service-role DB client for writes but gate every call on a real
// authenticated user who is an exec. Access-audit Wave 2 patch, 2026-04-24.
async function requireStaffUser(req: Request): Promise<
  | { user: { id: string; email?: string | null }; email: string | null }
  | { error: Response }
> {
  const authHeader = req.headers.get("Authorization") ?? "";
  const jwt = authHeader.replace(/^Bearer /i, "").trim();
  if (!jwt) {
    return {
      error: new Response(
        JSON.stringify({ error: "Missing Authorization header" }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } },
      ),
    };
  }
  const userClient = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
  });
  const { data: userData, error: authErr } = await userClient.auth.getUser(jwt);
  if (authErr || !userData?.user) {
    return {
      error: new Response(
        JSON.stringify({ error: "Invalid or expired JWT" }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } },
      ),
    };
  }
  const user = userData.user;
  // Staff gate: executive_committee=true on the matching members row
  const adminClient = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);
  const { data: memberRow } = await adminClient
    .from("members")
    .select("executive_committee, email")
    .eq("user_id", user.id)
    .maybeSingle();
  if (!memberRow?.executive_committee) {
    return {
      error: new Response(
        JSON.stringify({ error: "Forbidden — executive_committee required" }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } },
      ),
    };
  }
  return { user: { id: user.id, email: user.email }, email: memberRow.email ?? user.email ?? null };
}

async function auditLogAction(params: {
  action: string;
  actor_id: string | null;
  event: string;
  details?: Record<string, unknown>;
}) {
  try {
    const adminClient = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);
    await adminClient.from("audit_log").insert({
      action: "EDGE_FN",
      actor_id: params.actor_id,
      actor_role: params.actor_id ? "authenticated" : "service_role",
      schema_name: "public",
      table_name: `edge_fn:plaid`,
      row_id: null,
      context: { event: params.event, details: params.details ?? {} },
    });
  } catch (e) {
    console.error("[plaid] audit_log insert failed:", e);
  }
}

async function plaidRequest(endpoint: string, body: Record<string, unknown>) {
  const resp = await fetch(`${PLAID_BASE_URL}${endpoint}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      client_id: PLAID_CLIENT_ID,
      secret: PLAID_SECRET,
      ...body,
    }),
  });
  const data = await resp.json();
  if (!resp.ok) {
    // Keep Plaid's machine readable code on the error. Callers need to tell
    // "this bank connection needs a human to log in again", which is permanent
    // until someone acts, apart from a timeout, which is not.
    const err = new Error(`Plaid API error: ${data.error_message ?? data.error_code ?? resp.statusText}`) as
      Error & { plaidErrorCode?: string };
    err.plaidErrorCode = data.error_code;
    throw err;
  }
  return data;
}

// Best effort alert. A failed alert must never change the outcome of the thing
// it reports on.
async function alertTelegram(text: string): Promise<void> {
  try {
    const token = Deno.env.get("TELEGRAM_ALERT_BOT_TOKEN");
    const chatId = Deno.env.get("TELEGRAM_ALERT_CHAT_ID");
    if (!token || !chatId) return;
    await fetch(`https://api.telegram.org/bot${token}/sendMessage`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ chat_id: chatId, text }),
    });
  } catch (e) {
    console.error("[plaid] telegram alert failed:", String((e as Error)?.message ?? e));
  }
}

serve(async (req) => {
  const preflight = handleCors(req, { origin: "https://moyd.app" });
  if (preflight) return preflight;

  try {
    // Body is read BEFORE the gate because the cron path below is scoped to a
    // single action. req.json() may only be called once.
    const { action, ...params } = await req.json().catch(() => ({} as Record<string, unknown>));

    // 2026-08-20: cron path, deliberately NARROW.
    //
    // requireStaffUser() calls auth.getUser(), which by design accepts only a
    // *user* JWT. Job 74 (plaid-daily-sync) posts the service_role key, which
    // has no `sub`, so GoTrue rejected it and this function answered its own
    // 401 to every run. Confirmed on the running system: POST | 401 |
    // .../plaid at 2026-08-20T06:00:01Z. The daily transaction sync has never
    // completed.
    //
    // The x-cron-secret is accepted ONLY for `sync_transactions`, which pulls
    // transactions from Plaid into our tables. Every other action -- link
    // tokens, MEC report generation and the rest -- still requires a real
    // exec user JWT, so this does not widen access to the finance surface
    // beyond the one job that was already meant to run.
    const cronSecret = Deno.env.get("CRON_SECRET");
    const presentedCronSecret = req.headers.get("x-cron-secret") ?? "";
    const isCron = !!cronSecret &&
      presentedCronSecret === cronSecret &&
      action === "sync_transactions";

    let actorId: string | null = null;
    if (!isCron) {
      // Staff-gated: caller must hold a valid user JWT + executive_committee=true.
      const gate = await requireStaffUser(req);
      if ("error" in gate) return gate.error;
      actorId = gate.user.id;
    }

    const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);

    // Fire-and-forget audit log for this action
    auditLogAction({
      action: "EDGE_FN",
      actor_id: actorId,
      event: `plaid:${action ?? "unknown"}`,
      details: action === "generate_mec_report" ? { quarter: params.quarter } : undefined,
    });

    switch (action) {
      // ── Create Link Token (for Plaid Link UI) ──
      case "create_link_token": {
        const data = await plaidRequest("/link/token/create", {
          user: { client_user_id: "moyd-crm" },
          client_name: "MOYD CRM",
          products: ["transactions"],
          country_codes: ["US"],
          language: "en",
          redirect_uri: params.redirect_uri,
        });
        return new Response(JSON.stringify(data), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      // ── Exchange Public Token for Access Token ──
      case "exchange_token": {
        const data = await plaidRequest("/item/public_token/exchange", {
          public_token: params.public_token,
        });

        if (data.access_token) {
          // Get account info
          const accounts = await plaidRequest("/accounts/get", {
            access_token: data.access_token,
          });

          // Store permanently in Supabase.
          // Plaid returns the access_token exactly ONCE, at this moment, and
          // this upsert is the only copy that will ever exist. supabase-js
          // returns { data, error } and never throws, so the unchecked write
          // that used to be here would lose the token forever while still
          // telling the caller success:true, leaving a bank link that cannot
          // be recovered and cannot be diagnosed. Check it and fail loudly so
          // the user is told to link again while Plaid Link is still open.
          const { error: storeError } = await supabase.from("plaid_connections").upsert(
            {
              item_id: data.item_id,
              institution_id: params.institution_id ?? "unknown",
              institution_name: params.institution_name ?? "UMB Bank",
              access_token: data.access_token,
              account_ids: accounts.accounts?.map(
                (a: { account_id: string }) => a.account_id
              ),
              account_names: accounts.accounts?.map(
                (a: { name: string }) => a.name
              ),
              account_types: accounts.accounts?.map(
                (a: { type: string }) => a.type
              ),
              status: "active",
              updated_at: new Date().toISOString(),
            },
            { onConflict: "item_id" }
          );

          if (storeError) {
            console.error(
              `[plaid] FAILED to store access_token for item ${data.item_id}. The token is now lost and the institution must be linked again:`,
              storeError.message
            );
            return new Response(
              JSON.stringify({
                success: false,
                error:
                  "Bank connection could not be saved. Please link the account again.",
                detail: storeError.message,
              }),
              {
                status: 500,
                headers: { ...corsHeaders, "Content-Type": "application/json" },
              }
            );
          }
        } else {
          // No access_token in the exchange response means the link did not
          // happen. Returning success:true here would have been the same lie
          // as an unchecked write.
          console.error("[plaid] /item/public_token/exchange returned no access_token");
          return new Response(
            JSON.stringify({
              success: false,
              error: "Plaid did not return an access token. Please link the account again.",
            }),
            {
              status: 502,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            }
          );
        }

        return new Response(
          JSON.stringify({ success: true, item_id: data.item_id }),
          {
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
      }

      // ── Sync Transactions ──
      case "sync_transactions": {
        // On scheduled cron runs, skip connections already flagged needs_reauth
        // so a broken/unauthorized bank link does not fail every morning forever
        // (re-linking via exchange_token resets status to "active"). Manual staff
        // syncs from the CRM UI still include needs_reauth so an exec clicking
        // Sync sees the live error or clears the flag if Plaid recovered.
        const statuses = isCron ? ["active"] : ["active", "needs_reauth"];
        const { data: connections } = await supabase
          .from("plaid_connections")
          .select("*")
          .in("status", statuses);

        if (!connections?.length) {
          if (isCron) {
            const { count: needsReauthCount } = await supabase
              .from("plaid_connections")
              .select("id", { count: "exact", head: true })
              .eq("status", "needs_reauth");
            return new Response(
              JSON.stringify({
                success: true,
                skipped_needs_reauth: needsReauthCount ?? 0,
                added: 0,
                modified: 0,
                removed: 0,
                failures: [],
              }),
              {
                headers: { ...corsHeaders, "Content-Type": "application/json" },
              }
            );
          }
          return new Response(
            JSON.stringify({ error: "No active Plaid connections" }),
            {
              status: 400,
              headers: { ...corsHeaders, "Content-Type": "application/json" },
            }
          );
        }

        let totalAdded = 0;
        let totalModified = 0;
        let totalRemoved = 0;

        const failures: { institution: string; reason: string }[] = [];

        for (const conn of connections) {
          let hasMore = true;
          let cursor = conn.cursor ?? "";

          try {
          while (hasMore) {
            const data = await plaidRequest("/transactions/sync", {
              access_token: conn.access_token,
              cursor: cursor || undefined,
              count: 500,
            });

            // Insert new transactions
            if (data.added?.length) {
              const rows = data.added.map(
                (t: {
                  transaction_id: string;
                  account_id: string;
                  amount: number;
                  date: string;
                  name: string;
                  merchant_name: string;
                  category: string[];
                  category_id: string;
                  payment_channel: string;
                  pending: boolean;
                }) => ({
                  plaid_transaction_id: t.transaction_id,
                  plaid_connection_id: conn.id,
                  account_id: t.account_id,
                  amount: t.amount,
                  date: t.date,
                  name: t.name,
                  merchant_name: t.merchant_name,
                  category: t.category,
                  category_id: t.category_id,
                  payment_channel: t.payment_channel,
                  pending: t.pending,
                  // Auto-map payment type for MEC
                  mec_payment_type:
                    t.payment_channel === "online"
                      ? "R"
                      : t.payment_channel === "in store"
                      ? "C"
                      : "C",
                })
              );
              await supabase
                .from("bank_transactions")
                .upsert(rows, { onConflict: "plaid_transaction_id" });
              totalAdded += data.added.length;
            }

            // Update modified transactions
            if (data.modified?.length) {
              for (const t of data.modified) {
                await supabase
                  .from("bank_transactions")
                  .update({
                    amount: t.amount,
                    date: t.date,
                    name: t.name,
                    merchant_name: t.merchant_name,
                    pending: t.pending,
                  })
                  .eq("plaid_transaction_id", t.transaction_id);
              }
              totalModified += data.modified.length;
            }

            // Remove deleted transactions
            if (data.removed?.length) {
              const ids = data.removed.map(
                (t: { transaction_id: string }) => t.transaction_id
              );
              await supabase
                .from("bank_transactions")
                .delete()
                .in("plaid_transaction_id", ids);
              totalRemoved += data.removed.length;
            }

            hasMore = data.has_more;
            cursor = data.next_cursor;
          }

          // Save cursor for next sync. Reaching here means the bank answered,
          // so this also clears a needs_reauth flag from a previous run.
          await supabase
            .from("plaid_connections")
            .update({
              cursor: cursor,
              status: "active",
              last_synced_at: new Date().toISOString(),
              updated_at: new Date().toISOString(),
            })
            .eq("id", conn.id);
          } catch (e) {
            // One dead bank link must not abort the others, and it must not
            // leave the row claiming to be healthy. Before this, the throw went
            // straight out of the handler: the whole run 500'd, the row kept
            // saying "active", and the only trace was a Sentry event nobody was
            // watching. UMB sat unsynced for 139 days that way.
            const code = (e as { plaidErrorCode?: string }).plaidErrorCode;
            const needsLogin = code === "ITEM_LOGIN_REQUIRED" || code === "ITEM_ERROR";
            const reason = (e as Error).message;
            console.error(`[plaid] sync failed for ${conn.institution_name}: ${code ?? "unknown"} ${reason}`);
            failures.push({ institution: conn.institution_name, reason });

            if (needsLogin) {
              // Only a person can fix this, so say so rather than retrying
              // silently every morning for months.
              if (conn.status !== "needs_reauth") {
                await alertTelegram(
                  `Plaid: ${conn.institution_name} needs to be reconnected.\n` +
                  `The bank is asking for a fresh login, so transactions have stopped importing. ` +
                  `Reconnect it with Plaid Link update mode. Nothing else will fix it.`
                );
              }
              await supabase
                .from("plaid_connections")
                .update({ status: "needs_reauth", updated_at: new Date().toISOString() })
                .eq("id", conn.id);
            }
          }
        }

        return new Response(
          JSON.stringify({
            // A run that could not reach a bank is not a success, and the cron
            // should be able to tell without reading a log.
            success: failures.length === 0,
            added: totalAdded,
            modified: totalModified,
            removed: totalRemoved,
            failures,
          }),
          {
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
      }

      // ── Generate MEC Quarterly Report ──
      case "generate_mec_report": {
        const { quarter } = params; // e.g. "2026-Q1"
        if (!quarter || !/^\d{4}-Q[1-4]$/.test(quarter)) {
          return new Response(
            JSON.stringify({ error: 'Invalid quarter format. Use "YYYY-Q1" through "YYYY-Q4".' }),
            { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }
        const [year, q] = quarter.split("-");
        const qNum = parseInt(q.replace("Q", ""));
        const periodStart = `${year}-${String((qNum - 1) * 3 + 1).padStart(2, "0")}-01`;
        const periodEnd =
          qNum === 1
            ? `${year}-03-31`
            : qNum === 2
            ? `${year}-06-30`
            : qNum === 3
            ? `${year}-09-30`
            : `${year}-12-31`;
        const filingDeadline =
          qNum === 4
            ? `${parseInt(year) + 1}-01-15`
            : `${year}-${String(qNum * 3 + 1).padStart(2, "0")}-15`;

        // ── CD1_A: Contributions Received ──
        const { data: donations } = await supabase
          .from("donations")
          .select("*, donors(*)")
          .gte("donation_date", periodStart + "T00:00:00Z")
          .lte("donation_date", periodEnd + "T23:59:59Z")
          .eq("status", "completed")
          .order("donation_date");

        const cd1aRows: string[] = [];
        let totalContributions = 0;
        let monetaryTotal = 0;

        // Track cumulative aggregate per donor for MEC compliance
        const donorAggregates: Record<string, number> = {};

        for (const d of donations ?? []) {
          const donor = d.donors;
          if (!donor) continue;
          const nameParts = (donor.name ?? "").split(" ");
          const firstName = nameParts[0] ?? "";
          const lastName = nameParts.slice(1).join(" ") ?? "";
          const amount = d.amount ?? 0;
          totalContributions += amount;
          monetaryTotal += amount;

          // Cumulative aggregate for this donor in the reporting period
          const donorKey = donor.id ?? donor.name ?? "";
          donorAggregates[donorKey] = (donorAggregates[donorKey] ?? 0) + amount;

          // CD1_A: Committee Name, Business, First, Last, Addr1, Addr2, City, State, Zip, Employer, Occupation, Date, Amount, Aggregate, Type, Election
          cd1aRows.push(
            [
              "", // Committee Name
              "", // Business Name
              `"${firstName}"`,
              `"${lastName}"`,
              `"${donor.address ?? ""}"`,
              "", // Address 2
              `"${donor.city ?? ""}"`,
              `"${donor.state ?? ""}"`,
              `"${donor.zip_code ?? ""}"`,
              `"${donor.employer ?? ""}"`,
              `"${donor.occupation ?? ""}"`,
              d.donation_date
                ? new Date(d.donation_date).toLocaleDateString("en-US")
                : "",
              amount.toFixed(2),
              donorAggregates[donorKey].toFixed(2), // Cumulative aggregate for period
              "M", // Monetary
              "G", // General election
            ].join(",")
          );
        }

        // ── CD3_B: Expenditures ──
        const { data: expenditures } = await supabase
          .from("bank_transactions")
          .select("*")
          .gte("date", periodStart)
          .lte("date", periodEnd + "T23:59:59Z")
          .eq("mec_included", true)
          .gt("amount", 0) // Positive = debits/expenses in Plaid
          .order("date");

        const cd3bRows: string[] = [];
        let totalExpenditures = 0;

        // Sum ALL expenditures for the total, but only ITEMIZE those over $100 in the CSV
        for (const t of expenditures ?? []) {
          const amount = Math.abs(t.amount);
          totalExpenditures += amount;
          if (amount < 100) continue; // MEC only requires itemization over $100

          cd3bRows.push(
            [
              `"${t.merchant_name ?? t.name ?? ""}"`, // Company Name
              "", // First Name
              "", // Last Name
              `"${t.mec_payee_address ?? ""}"`,
              "", // Address 2
              `"${t.mec_payee_city ?? ""}"`,
              `"${t.mec_payee_state ?? ""}"`,
              `"${t.mec_payee_zip ?? ""}"`,
              new Date(t.date).toLocaleDateString("en-US"),
              `"${t.mec_purpose ?? (t.category?.[0] ?? "Operating Expenses")}"`,
              "", // Aggregate (only for Campaign Worker)
              amount.toFixed(2),
              t.mec_expenditure_type ?? "P",
              t.mec_payment_type ?? "C",
            ].join(",")
          );
        }

        // Build CSV strings
        const cd1aHeader =
          "Committee Name,Business/Org Name,First Name,Last Name,Address 1,Address 2,City,State,Zip,Employer,Occupation,Date,Contribution Amount,Contribution Aggregate Amount,Contr Type,Election Type";
        const cd1aCsv = cd1aHeader + "\n" + cd1aRows.join("\n");

        const cd3bHeader =
          "Company Name,First Name,Last Name,Address 1,Address 2,City,State,Zip,Expnd Date,Expnd Purpose,Expenditure Aggregate Amount,Expenditure Amount,Expenditure Type,Payment Type";
        const cd3bCsv = cd3bHeader + "\n" + cd3bRows.join("\n");

        // Upload CSVs to Supabase storage
        const cd1aFile = `mec-reports/${quarter}-CD1A-contributions.csv`;
        const cd3bFile = `mec-reports/${quarter}-CD3B-expenditures.csv`;

        await supabase.storage
          .from("governing-documents")
          .upload(cd1aFile, new TextEncoder().encode(cd1aCsv), {
            contentType: "text/csv",
            upsert: true,
          });
        await supabase.storage
          .from("governing-documents")
          .upload(cd3bFile, new TextEncoder().encode(cd3bCsv), {
            contentType: "text/csv",
            upsert: true,
          });

        const cd1aUrl = supabase.storage
          .from("governing-documents")
          .getPublicUrl(cd1aFile).data.publicUrl;
        const cd3bUrl = supabase.storage
          .from("governing-documents")
          .getPublicUrl(cd3bFile).data.publicUrl;

        // Save report record
        await supabase.from("mec_reports").upsert(
          {
            quarter,
            period_start: periodStart,
            period_end: periodEnd,
            filing_deadline: filingDeadline,
            status: "ready",
            total_contributions: totalContributions,
            contribution_count: cd1aRows.length,
            monetary_contributions: monetaryTotal,
            inkind_contributions: 0,
            total_expenditures: totalExpenditures,
            expenditure_count: cd3bRows.length,
            cd1a_csv_url: cd1aUrl,
            cd3b_csv_url: cd3bUrl,
            generated_at: new Date().toISOString(),
            generated_by: actorId,
            updated_at: new Date().toISOString(),
          },
          { onConflict: "quarter" }
        );

        return new Response(
          JSON.stringify({
            success: true,
            quarter,
            contributions: {
              count: cd1aRows.length,
              total: totalContributions,
              csv_url: cd1aUrl,
            },
            expenditures: {
              count: cd3bRows.length,
              total: totalExpenditures,
              csv_url: cd3bUrl,
            },
          }),
          {
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
      }

      // ── Get Connection Status ──
      case "status": {
        const { data: connections } = await supabase
          .from("plaid_connections")
          .select("id, institution_name, account_names, status, last_synced_at")
          .eq("status", "active");

        const { data: reports } = await supabase
          .from("mec_reports")
          .select("*")
          .order("period_start", { ascending: false })
          .limit(4);

        return new Response(
          JSON.stringify({ connections, reports }),
          {
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
      }

      default:
        return new Response(
          JSON.stringify({ error: `Unknown action: ${action}` }),
          {
            status: 400,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
    }
  } catch (error: unknown) {
    return new Response(
      JSON.stringify({ error: error instanceof Error ? error.message : String(error) }),
      {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }
    );
  }
});
