// Enumerates the set of Gmail mailboxes the mail client must watch / poll /
// renew. Two mailbox kinds exist in `mail_aliases`:
//
//   - shared_alias: N mail_aliases rows rolled up under SHARED_MAILBOX
//     (andrew@moyoungdemocrats.org). One Gmail users.watch covers all of them;
//     messages are classified into the right alias by walking headers via
//     messageMatchesAlias.
//
//   - self_owned: a dedicated Workspace seat (Andrew/Dustin). Each has its own
//     users.watch + history watermark.
//
// Because SHARED_MAILBOX is ALSO Andrew's own self_owned mailbox, a single
// WatchedMailbox entry can carry BOTH an `ownerAlias` and `sharedAliases`.
// `enumerateWatchedMailboxes` merges them by `mailboxEmail` so each physical
// Gmail mailbox gets exactly ONE users.watch, ONE mail_pubsub_state row, and
// ONE poll / push / reconcile pass.

import type { SupabaseClient } from "jsr:@supabase/supabase-js@2";
import { messageMatchesAlias } from "./email-utils.ts";

export const SHARED_MAILBOX = "andrew@moyoungdemocrats.org";

export type MailboxKind = "shared_alias" | "self_owned";

export interface MailboxAlias {
  userId: string;
  aliasEmail: string;
  displayName: string;
}

export interface WatchedMailbox {
  /** Address used as the Gmail DWD subject + key into mail_pubsub_state. */
  mailboxEmail: string;
  /** The self_owned alias whose primary seat is this mailbox, if any. */
  ownerAlias: MailboxAlias | null;
  /** Provisioned shared_alias rows hosted on this mailbox. */
  sharedAliases: MailboxAlias[];
}

/**
 * Reads mail_aliases (active, verified rows only) and returns the deduplicated
 * set of physical Gmail mailboxes the system should watch.
 *
 * When a self_owned row's email equals SHARED_MAILBOX, both its `ownerAlias`
 * and all `sharedAliases` are merged into a single WatchedMailbox entry.
 */
export async function enumerateWatchedMailboxes(
  sb: SupabaseClient,
): Promise<WatchedMailbox[]> {
  const { data, error } = await sb
    .from("mail_aliases")
    .select("user_id, alias_email, display_name, mailbox_kind")
    .is("revoked_at", null)
    .eq("gmail_send_as_verified", true);
  if (error) throw new Error(`alias_query_failed: ${error.message}`);

  const rows = (data ?? []) as Array<{
    user_id: string;
    alias_email: string;
    display_name: string;
    mailbox_kind: MailboxKind;
  }>;

  const byMailbox = new Map<string, WatchedMailbox>();
  const getOrCreate = (mailboxEmail: string): WatchedMailbox => {
    const key = mailboxEmail.toLowerCase();
    let entry = byMailbox.get(key);
    if (!entry) {
      entry = {
        mailboxEmail: key,
        ownerAlias: null,
        sharedAliases: [],
      };
      byMailbox.set(key, entry);
    }
    return entry;
  };

  for (const r of rows) {
    const a: MailboxAlias = {
      userId: r.user_id,
      aliasEmail: r.alias_email.toLowerCase(),
      displayName: r.display_name ?? "",
    };
    if (r.mailbox_kind === "self_owned") {
      const entry = getOrCreate(a.aliasEmail);
      entry.ownerAlias = a;
    } else {
      const entry = getOrCreate(SHARED_MAILBOX);
      entry.sharedAliases.push(a);
    }
  }

  return Array.from(byMailbox.values());
}

/**
 * Classifies a Gmail message inside `mailbox` to its owning MailboxAlias for
 * cache attribution and vacation auto-reply routing.
 *
 * Checks `sharedAliases` first (exact RFC 5322 header match) so mail for an
 * exec hosted on SHARED_MAILBOX is attributed to that exec rather than the
 * mailbox owner. Any message not matching a hosted shared alias falls back to
 * `ownerAlias` (Andrew's personal/org mail on andrew@, or Dustin's on dustin@).
 */
export function classifyMessageAlias(
  headers: Record<string, string>,
  mailbox: WatchedMailbox,
): MailboxAlias | null {
  for (const a of mailbox.sharedAliases) {
    if (messageMatchesAlias(headers, a.aliasEmail)) {
      return a;
    }
  }
  return mailbox.ownerAlias;
}
