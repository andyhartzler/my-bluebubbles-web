// mail-labels-get: returns the user-defined Gmail label IDs (Answered,
// Forwarded) for the caller's mailbox (andrew@ for shared aliases, or the
// caller's own mailbox for self_owned seats). Looks them up on Gmail and
// creates them on demand if missing, caching per mailbox in isolate memory.
import { getGoogleAccessToken } from "../_shared/google-auth.ts";
import { resolveCaller } from "../_shared/alias-resolver.ts";
import { handleCors, corsHeaders } from "../_shared/cors.ts";

const GMAIL_API = "https://gmail.googleapis.com/gmail/v1/users/me";
const CACHE_TTL_MS = 60 * 60 * 1000;

interface CachedLabels {
  answeredLabelId: string;
  forwardedLabelId: string;
  expiresAt: number;
}

const labelCache = new Map<string, CachedLabels>();

async function ensureMailboxLabels(subject: string): Promise<{
  answeredLabelId: string;
  forwardedLabelId: string;
}> {
  const now = Date.now();
  const cached = labelCache.get(subject);
  if (cached && cached.expiresAt > now) {
    return {
      answeredLabelId: cached.answeredLabelId,
      forwardedLabelId: cached.forwardedLabelId,
    };
  }

  const tok = await getGoogleAccessToken({
    subject,
    scopes: ["https://www.googleapis.com/auth/gmail.modify"],
  });

  const listRes = await fetch(`${GMAIL_API}/labels`, {
    headers: { Authorization: `Bearer ${tok}` },
    signal: AbortSignal.timeout(10_000),
  });
  if (!listRes.ok) {
    throw new Error(`labels.list failed ${listRes.status}: ${await listRes.text().catch(() => "")}`);
  }
  const listData = await listRes.json();
  const byName = new Map<string, string>();
  for (const label of (listData.labels ?? []) as Array<{ id?: string; name?: string }>) {
    if (label.name && label.id) {
      byName.set(label.name.toLowerCase(), label.id);
    }
  }

  const ensureOne = async (name: string): Promise<string> => {
    const existing = byName.get(name.toLowerCase());
    if (existing) return existing;

    const createRes = await fetch(`${GMAIL_API}/labels`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${tok}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        name,
        labelListVisibility: "labelHide",
        messageListVisibility: "show",
      }),
      signal: AbortSignal.timeout(10_000),
    });
    if (!createRes.ok) {
      throw new Error(`labels.create(${name}) failed ${createRes.status}: ${await createRes.text().catch(() => "")}`);
    }
    const created = await createRes.json();
    return String(created.id ?? "");
  };

  const [answeredLabelId, forwardedLabelId] = await Promise.all([
    ensureOne("Answered"),
    ensureOne("Forwarded"),
  ]);

  if (answeredLabelId && forwardedLabelId) {
    labelCache.set(subject, {
      answeredLabelId,
      forwardedLabelId,
      expiresAt: now + CACHE_TTL_MS,
    });
  }

  return { answeredLabelId, forwardedLabelId };
}

Deno.serve(async (req) => {
  const _cors = handleCors(req);
  if (_cors) return _cors;
  if (req.method !== "POST") return new Response("Use POST", { status: 405 });
  const caller = await resolveCaller(req);
  if (caller instanceof Response) return caller;

  try {
    const labels = await ensureMailboxLabels(caller.impersonationSubject);
    return new Response(
      JSON.stringify(labels),
      { headers: { ...corsHeaders(), "Content-Type": "application/json" } },
    );
  } catch (err) {
    console.warn(`[mail-labels-get] Gmail label resolution failed for ${caller.impersonationSubject}:`, err);
    return new Response(
      JSON.stringify({
        answeredLabelId: Deno.env.get("GMAIL_LABEL_ANSWERED_ID") ?? "",
        forwardedLabelId: Deno.env.get("GMAIL_LABEL_FORWARDED_ID") ?? "",
      }),
      { headers: { ...corsHeaders(), "Content-Type": "application/json" } },
    );
  }
});
