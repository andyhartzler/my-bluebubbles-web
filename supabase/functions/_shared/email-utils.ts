// RFC 5322 address extraction + exact-match alias check + send-as
// authorization helper for the mail-send / mail-draft-* edge fns.
//
// THIS IS A TRUST BOUNDARY. The mail-list, mail-thread-get, mail-message-get,
// and mail-pubsub-receiver functions all use messageMatchesAlias() to confirm
// a caller is authorized to see a message. Substring matching (e.g.,
// `header.includes("sam@")`) is unsafe — `sam@...` would match `samantha@...`.
// Always use exact equality on the parsed email portion.

/**
 * Extracts the email-address portion from an RFC 5322 header value.
 * Handles all of:
 *   "Andrew Hartzler" <andrew@example.com>   ->  andrew@example.com
 *   andrew@example.com                       ->  andrew@example.com
 *   <andrew@example.com>                     ->  andrew@example.com
 * Returns lowercase email, or null if the value is unparseable.
 */
export function extractEmail(
  headerValue: string | undefined | null,
): string | null {
  if (!headerValue) return null;
  const v = headerValue.trim();
  // Prefer angle-bracket form — display names may contain emails too;
  // per RFC 5322 the actual address is in the LAST angle-bracket pair.
  // (A display name like `"Andrew <chelsea@example.com>"` followed by
  //  `<real@evil.com>` would otherwise spoof a different alias if we
  //  picked the FIRST match.)
  const angMatches = [...v.matchAll(/<\s*([^<>\s]+@[^<>\s]+)\s*>/g)];
  if (angMatches.length > 0) {
    return angMatches[angMatches.length - 1][1].toLowerCase();
  }
  // Bare email — entire value is just an address with no display name.
  if (/^[^\s<>"]+@[^\s<>"]+$/.test(v)) return v.toLowerCase();
  // Last-resort: scan for the LAST email-shaped substring (same intent
  // as the angle-bracket case — the actual address is at the end).
  const bareMatches = [
    ...v.matchAll(/([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})/g),
  ];
  if (bareMatches.length > 0) {
    return bareMatches[bareMatches.length - 1][1].toLowerCase();
  }
  return null;
}

/** Like extractEmail but for a comma-separated header (To:, Cc:, Bcc:). */
export function extractEmailList(
  headerValue: string | undefined | null,
): string[] {
  if (!headerValue) return [];
  return headerValue
    .split(",")
    .map(extractEmail)
    .filter((s): s is string => s != null);
}

const REPEATABLE_ADDRESS_HEADERS = new Set([
  "delivered-to",
  "to",
  "cc",
  "bcc",
]);

/**
 * Normalizes Gmail payload headers into a lowercase-keyed record.
 * Repeatable address headers (Delivered-To, To, Cc, Bcc) are joined with ", "
 * instead of overwritten so multiple Delivered-To headers on a shared mailbox
 * are all preserved for alias matching.
 */
export function messageHeadersToRecord(
  rawHeaders: Array<{ name: string; value: string }> | undefined | null,
): Record<string, string> {
  const out: Record<string, string> = {};
  for (const h of rawHeaders ?? []) {
    const key = h.name.toLowerCase();
    if (REPEATABLE_ADDRESS_HEADERS.has(key) && out[key]) {
      out[key] = `${out[key]}, ${h.value}`;
    } else {
      out[key] = h.value;
    }
  }
  return out;
}

/**
 * Returns true iff `alias` matches one of the addresses in the message
 * headers (Delivered-To, To, Cc, Bcc, From). Case-insensitive, exact-match
 * on the extracted email — NOT substring containment.
 *
 * NOTE: callers fetching `Bcc` in their `metadataHeaders=` query enable
 * the match against Bcc'd recipients. Read paths (mail-list /
 * mail-thread-get / mail-message-get) intentionally OMIT Bcc so the
 * recipient list stays confidential — bcc'd recipients won't see the
 * message in their inbox. Write/delete paths (mail-mutation /
 * mail-permanent-delete / mail-attachment-get / mail-eml-get /
 * mail-reconcile-nightly / mail-unsubscribe) include Bcc so a bcc'd
 * recipient can still operate on a message whose ID they already have.
 */
export function messageMatchesAlias(
  headers: Record<string, string>,
  alias: string,
): boolean {
  const target = alias.toLowerCase();
  const candidates: string[] = [];
  for (const key of ["delivered-to", "to", "cc", "bcc", "from"]) {
    const v = headers[key];
    if (v) candidates.push(...extractEmailList(v));
  }
  return candidates.includes(target);
}

/**
 * Strict From-only ownership check for unsent Gmail drafts.
 *
 * Unlike delivered/sent messages, an unsent draft in a shared mailbox may list
 * another exec in To: or Cc: before it is ever sent. Only the From: address
 * owns a draft — checking To:/Cc: would let a shared_alias exec read, edit, or
 * send the mailbox owner's unsent drafts addressed to them.
 */
export function draftMatchesAlias(
  headers: Record<string, string>,
  alias: string,
): boolean {
  return extractEmail(headers["from"]) === alias.toLowerCase();
}

/**
 * Resolves and authorizes the From: address for a self_owned mailbox's
 * outbound message. Returns the address Gmail should treat as the
 * sender, or `null` if the requested address isn't on the caller's
 * verified sendAs list.
 *
 *   - If `requested` is null/empty/equal to the caller's primary
 *     mailbox, return the primary — no API call needed.
 *   - Otherwise hit Gmail's `users.settings.sendAs` and confirm the
 *     address has `verificationStatus === "accepted"`. If it does,
 *     return it; if not, return null.
 *
 * Display name is the matching sendAs entry's displayName, falling
 * back to the address itself.
 *
 * THIS IS A TRUST BOUNDARY. mail-send and mail-draft-* MUST refuse
 * to use a client-supplied From: that this helper rejects — otherwise
 * a self_owned exec could spoof any address by typing it in the
 * composer.
 */
export interface ResolvedSendAs {
  email: string;
  displayName: string;
}

export async function resolveSendAsForSelfOwned(
  accessToken: string,
  primaryEmail: string,
  requested: string | undefined | null,
  primaryDisplayName: string,
): Promise<ResolvedSendAs | null> {
  const want = (requested ?? "").trim().toLowerCase();
  if (!want || want === primaryEmail.toLowerCase()) {
    return { email: primaryEmail.toLowerCase(), displayName: primaryDisplayName };
  }

  const r = await fetch(
    "https://gmail.googleapis.com/gmail/v1/users/me/settings/sendAs",
    { headers: { Authorization: `Bearer ${accessToken}` } },
  );
  if (!r.ok) return null;
  const body = await r.json();
  const entries = Array.isArray(body.sendAs) ? body.sendAs : [];
  for (const e of entries) {
    const sendAs = (e.sendAsEmail as string | undefined)?.toLowerCase();
    if (sendAs !== want) continue;
    const isPrimary = e.isPrimary === true ||
      sendAs === primaryEmail.toLowerCase();
    if (!isPrimary && e.verificationStatus !== "accepted") return null;
    return {
      email: sendAs,
      displayName: (e.displayName as string | undefined)?.trim() || sendAs,
    };
  }
  return null;
}
