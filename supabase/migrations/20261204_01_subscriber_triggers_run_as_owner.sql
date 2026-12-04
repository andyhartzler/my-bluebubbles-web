-- Public newsletter signups (anon inserts into public.subscribers) have never
-- succeeded. The website forms (SubscribeForm, NewsletterBridge: source
-- 'website'; events subscribe page: 'events-website') insert with the anon
-- key, and RLS policy subscribers_public_insert allows it, but the BEFORE
-- trigger auto_link_and_enrich_subscriber() ran as the caller and reads
-- public.members and public.donors, which anon cannot SELECT. Every anon
-- insert died with 42501 "permission denied for table members" before the
-- policy's WITH CHECK was even evaluated. No subscriber with source 'website'
-- exists at all.
--
-- These are trigger functions maintaining derived data the caller has no
-- business reading or writing directly (member/donor linkage, the knowledge
-- index, the attendee -> subscriber mirror). They run as their owner. A
-- trigger function cannot be called directly, so SECURITY DEFINER exposes
-- nothing beyond the trigger itself. search_path is pinned empty and every
-- relation is schema-qualified.
--
-- auto_create_subscriber_from_attendee has the same defect for anon RSVPs
-- (event_attendees_public_rsvp allows anon inserts; the trigger SELECTs and
-- upserts public.subscribers, which anon cannot read or update). The current
-- RSVP route uses the service role, but the policy is the contract.

create or replace function public.auto_link_and_enrich_subscriber()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_member public.members%rowtype;
  v_donor public.donors%rowtype;
begin
  select * into v_member from public.members where email = new.email limit 1;
  select * into v_donor from public.donors where email = new.email limit 1;

  new.member_id := v_member.id;
  new.donor_id := v_donor.id;

  if v_member.id is not null then
    if new.phone is null and v_member.phone is not null then
      new.phone := v_member.phone;
      new.phone_e164 := v_member.phone_e164;
    end if;
    new.date_of_birth := coalesce(new.date_of_birth, v_member.date_of_birth);
    new.address := coalesce(new.address, v_member.address);
    new.county := coalesce(new.county, v_member.county);
    new.congressional_district := coalesce(new.congressional_district, v_member.congressional_district);
    new.house_district := coalesce(new.house_district, v_member.house_district);
    new.senate_district := coalesce(new.senate_district, v_member.senate_district);
  end if;

  if v_donor.id is not null then
    if new.phone is null and v_donor.phone is not null then
      new.phone := v_donor.phone;
      new.phone_e164 := v_donor.phone_e164;
    end if;
    new.date_of_birth := coalesce(new.date_of_birth, v_donor.date_of_birth);
    new.address := coalesce(new.address, v_donor.address);
    new.city := coalesce(new.city, v_donor.city);
    new.state := coalesce(new.state, v_donor.state);
    new.zip_code := coalesce(new.zip_code, v_donor.zip_code);
    new.county := coalesce(new.county, v_donor.county);
    new.congressional_district := coalesce(new.congressional_district, v_donor.congressional_district);
    new.employer := coalesce(new.employer, v_donor.employer);
  end if;

  new.last_synced_at := now();
  return new;
end;
$function$;

-- Bodies already schema-qualify every relation; only the execution context changes.
alter function public.sync_table_to_knowledge() security definer set search_path = '';
alter function public.remove_from_knowledge_on_delete() security definer set search_path = '';
alter function public.auto_create_subscriber_from_attendee() security definer set search_path = '';
