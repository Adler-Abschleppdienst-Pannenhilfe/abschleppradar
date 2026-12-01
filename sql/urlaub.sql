-- =====================================================================
-- AbschleppRadar — Tatil / Betriebsruhe (01.12.2026)
--
-- Ne yapar: Partner "şu tarihten şu tarihe kapalıyım" diyebilir.
-- O aralıkta ona hiç bildirim gitmez (Telegram da, push da), kendi
-- firma linkinden gelen özel talep de ona ayrılmaz. Tarih geçince
-- kendiliğinden geri açılır — elle bir şey yapmaya gerek yok.
--
-- NASIL ÇALIŞTIRILIR: Supabase → SQL Editor → bu dosyanın tamamını
-- yapıştır → RUN. Baştan sona tek seferde çalıştırılır, güvenli.
-- Hiçbir veri silinmez, sadece iki yeni sütun eklenir.
-- =====================================================================

begin;

-- 1) İki yeni sütun -----------------------------------------------------
alter table public.drivers
  add column if not exists urlaub_von date,
  add column if not exists urlaub_bis date;

alter table public.drivers drop constraint if exists drivers_urlaub_check;
alter table public.drivers
  add constraint drivers_urlaub_check check (
    (urlaub_von is null and urlaub_bis is null)
    or (urlaub_von is not null and urlaub_bis is not null and urlaub_bis >= urlaub_von)
  );

comment on column public.drivers.urlaub_von is 'Betriebsruhe ab (einschliesslich), Europe/Berlin';
comment on column public.drivers.urlaub_bis is 'Betriebsruhe bis (einschliesslich), Europe/Berlin';


-- 2) Yardımcı fonksiyon: şu an tatilde mi? ------------------------------
create or replace function public.im_urlaub(p_von date, p_bis date)
returns boolean language sql stable
set search_path to 'public'
as $f$
  select p_von is not null
     and p_bis is not null
     and (now() at time zone 'Europe/Berlin')::date between p_von and p_bis;
$f$;

revoke all on function public.im_urlaub(date, date) from public;
grant execute on function public.im_urlaub(date, date) to authenticated, anon;


-- 3) Partner kendi tatilini girer/siler ---------------------------------
create or replace function public.set_urlaub(p_von date, p_bis date)
returns boolean language plpgsql security definer
set search_path to 'public'
as $f$
begin
  if not public.is_approved_driver() then
    raise exception 'Konto noch nicht freigeschaltet';
  end if;

  -- beide leer = Betriebsruhe beenden
  if p_von is null and p_bis is null then
    update drivers set urlaub_von = null, urlaub_bis = null, updated_at = now()
    where id = auth.uid();
    return true;
  end if;

  if p_von is null or p_bis is null then
    raise exception 'Bitte Anfang und Ende der Betriebsruhe angeben';
  end if;
  if p_bis < p_von then
    raise exception 'Das Ende darf nicht vor dem Anfang liegen';
  end if;
  if p_bis < (now() at time zone 'Europe/Berlin')::date then
    raise exception 'Das Ende liegt in der Vergangenheit';
  end if;
  if p_bis > (now() at time zone 'Europe/Berlin')::date + 365 then
    raise exception 'Bitte höchstens ein Jahr im Voraus eintragen';
  end if;

  update drivers set urlaub_von = p_von, urlaub_bis = p_bis, updated_at = now()
  where id = auth.uid();
  return true;
end $f$;

revoke all on function public.set_urlaub(date, date) from public;
grant execute on function public.set_urlaub(date, date) to authenticated;


-- 4) Bildirim dağıtımı tatili dikkate alsın -----------------------------
--    (fonksiyonun geri kalanı aynı, sadece bir koşul eklendi)
CREATE OR REPLACE FUNCTION public.notify_request(p_id uuid, p_only uuid DEFAULT NULL::uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare r requests; d record; v_dist numeric; v_probs text; v_text text; v_footer text; v_typ text;
  v_app text := public.app_url() || '#fahrer';
begin
  select * into r from requests where id = p_id;
  if r.id is null or r.status <> 'neu' then return; end if;
  v_typ := case when r.kategorie = 'werkstatt' then 'werkstatt' else 'abschlepper' end;

  select string_agg(case p
    when 'abschleppen' then '🚛 Abschleppen' when 'starthilfe' then '🔋 Starthilfe'
    when 'reifen' then '🛞 Reifenwechsel' when 'schluessel' then '🔑 Ausgesperrt'
    when 'kraftstoff' then '⛽ Kein Kraftstoff' when 'unfall' then '⚠️ Unfall'
    else '🔧 Sonstiges' end, ', ') into v_probs
  from unnest(r.probleme) p;

  v_footer := case
    when p_only is not null then E'\n\n⭐ Direktanfrage über Ihren Firmen-Link – nur Sie sehen diesen Auftrag in den nächsten 5 Minuten. Geben Sie Festpreis und Ankunftszeit an.'
    when r.kategorie = 'werkstatt' then E'\n\n💶 Geben Sie in der App eine unverbindliche Preisschätzung mit kurzer Begründung ab – der Kunde wählt.'
    when r.wann = 'termin' then E'\n\n💶 Termin-Auftrag: Geben Sie in der App ein Angebot ab – der Kunde wählt.'
    -- Seit dem Angebots-Verfahren (13.11.) gilt NICHT mehr "wer zuerst annimmt":
    -- der Kunde wählt aus den Angeboten aus.
    else E'\n\n💶 Geben Sie in der App Festpreis und Ankunftszeit an – der Kunde wählt aus. Bitte erst losfahren, wenn Ihr Angebot angenommen wurde.' end;

  for d in
    select id, telegram_chat_id, lat, lng, radius_km, status from drivers
    where approved and typ = v_typ
      and (telegram_chat_id is not null or exists (select 1 from push_subs ps where ps.driver_id = drivers.id))
      and (case when p_only is not null then id = p_only and status <> 'offline'
                else status = 'verfuegbar' and id is distinct from r.bevorzugt_driver end)
      -- NEU: außerhalb der eigenen Öffnungszeiten keine Benachrichtigung.
      -- Keine Zeiten eingetragen -> wie bisher benachrichtigen.
      -- Direktanfrage über den eigenen Firmen-Link -> immer benachrichtigen.
      and (p_only is not null
           or coalesce(public.ist_offen(drivers.notdienst_24h, drivers.oeffnung_von,
                                        drivers.oeffnung_bis, drivers.offen_sa, drivers.offen_so), true))
      -- NEU: waehrend der Betriebsruhe gar keine Benachrichtigung, auch nicht
      -- ueber den eigenen Firmen-Link.
      and not public.im_urlaub(drivers.urlaub_von, drivers.urlaub_bis)
  loop
    v_dist := null;
    if d.lat is not null and d.lng is not null then
      v_dist := 6371 * 2 * asin(sqrt(
        power(sin(radians(r.lat - d.lat) / 2), 2) +
        cos(radians(d.lat)) * cos(radians(r.lat)) * power(sin(radians(r.lng - d.lng) / 2), 2)));
      continue when p_only is null and v_dist > d.radius_km;
    end if;
    if r.kategorie = 'werkstatt' then
      v_text := '🔧 Neue Werkstatt-Anfrage Nr. ' || r.nr
        || E'\n🚗 ' || r.marke || coalesce(' ' || r.modell, '')
        || E'\n📍 ' || r.ort
        || case when v_dist is not null then ' (' || replace(round(v_dist, 1)::text, '.', ',') || ' km)' else '' end
        || E'\n📝 ' || left(coalesce(r.notiz, ''), 300)
        || coalesce(E'\n📅 Wunschtermin: ' || to_char(r.termin at time zone 'Europe/Berlin', 'DD.MM.'), '')
        || v_footer;
    else
      v_text := '🚨 Neuer Auftrag Nr. ' || r.nr || E'\n' || coalesce(v_probs, '')
        || E'\n📍 ' || r.strasse || ', ' || r.ort
        || case when v_dist is not null then ' (' || replace(round(v_dist, 1)::text, '.', ',') || ' km)' else '' end
        || E'\n🚗 ' || r.marke || coalesce(' ' || r.modell, '')
        || E'\n⏱ ' || case when r.wann = 'sofort' then 'Sofort'
                          else coalesce('Termin ' || to_char(r.termin at time zone 'Europe/Berlin', 'DD.MM. HH24:MI'), 'Termin') end
        || coalesce(E'\n🏁 Ziel: ' || r.ziel || coalesce(' (ca. ' || round(r.ziel_km)::text || ' km Fahrstrecke)', ''), '')
        || v_footer;
    end if;
    if d.telegram_chat_id is not null then
      perform public.tg_send(d.telegram_chat_id, v_text, '📲 Auftrag in der App ansehen', v_app);
    end if;
    perform public.push_send(public.push_subs_json(array[d.id], null),
      split_part(v_text, E'\n', 1),
      regexp_replace(substr(v_text, strpos(v_text, E'\n') + 1), E'\n\n.*$', ''),
      v_app, 'auftrag-' || r.nr);
  end loop;
end $_$;


-- 5) Firma linkinden gelen özel talep tatilde ayrılmasın ----------------
--    (fonksiyonun geri kalanı aynı, sadece bir koşul eklendi)
CREATE OR REPLACE FUNCTION public.create_request(p_lat double precision, p_lng double precision, p_ort text, p_strasse text, p_marke text, p_modell text, p_kennzeichen text, p_probleme text[], p_ziel text, p_notiz text, p_wann text, p_termin timestamp with time zone, p_name text, p_tel text, p_mail text, p_firma text DEFAULT NULL::text, p_ziel_km numeric DEFAULT NULL::numeric) RETURNS json
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare v_id uuid; v_nr bigint; v_token uuid; v_pref uuid;
begin
  if p_lat is null or p_lng is null or p_lat not between 46 and 56 or p_lng not between 2 and 17 then
    raise exception 'Standort ungültig';
  end if;
  if coalesce(char_length(trim(p_strasse)),0) < 2 or char_length(p_strasse) > 200 then
    raise exception 'Bitte Straße bzw. Standort angeben';
  end if;
  if coalesce(char_length(trim(p_marke)),0) < 2 or char_length(p_marke) > 60 then
    raise exception 'Bitte Fahrzeugmarke angeben';
  end if;
  if p_probleme is null or cardinality(p_probleme) = 0 or cardinality(p_probleme) > 7
     or not (p_probleme <@ array['abschleppen','starthilfe','reifen','schluessel','kraftstoff','unfall','sonstiges']) then
    raise exception 'Bitte Problem auswählen';
  end if;
  if p_wann not in ('sofort','termin') then raise exception 'Zeitpunkt ungültig'; end if;
  if p_wann = 'termin' and (p_termin is null or p_termin < now() - interval '1 hour') then
    raise exception 'Bitte gültigen Termin wählen';
  end if;
  if coalesce(char_length(trim(p_name)),0) < 2 or char_length(p_name) > 100 then
    raise exception 'Bitte Namen angeben';
  end if;
  if char_length(regexp_replace(coalesce(p_tel,''), '\D', '', 'g')) < 6 or char_length(p_tel) > 40 then
    raise exception 'Bitte gültige Telefonnummer angeben';
  end if;
  if (select count(*) from request_contacts c join requests r on r.id = c.request_id
      where c.tel = trim(p_tel) and r.status = 'neu' and r.created_at > now() - interval '1 hour') >= 3 then
    raise exception 'Zu viele Anfragen – bitte kurz warten';
  end if;

  -- Firmen-Link: nur wenn die Firma freigeschaltet und nicht offline ist
  if coalesce(trim(p_firma), '') <> '' then
    select id into v_pref from drivers
    where kurz = lower(trim(p_firma)) and approved and pro and status <> 'offline'
      -- NEU: wer Betriebsruhe eingetragen hat, bekommt auch keine Direktanfrage
      -- exklusiv zugeteilt - sonst wartet der Kunde 5 Minuten auf niemanden.
      and not public.im_urlaub(urlaub_von, urlaub_bis);
  end if;

  insert into requests (lat, lng, ort, strasse, marke, modell, kennzeichen, probleme, ziel, notiz, wann, termin,
                        bevorzugt_driver, exklusiv_bis, alle_benachrichtigt, ziel_km)
  values (p_lat, p_lng, coalesce(left(trim(p_ort),80),''), trim(p_strasse), trim(p_marke),
          left(nullif(trim(p_modell),''),60), left(nullif(trim(p_kennzeichen),''),20), p_probleme,
          left(nullif(trim(p_ziel),''),200), left(nullif(trim(p_notiz),''),500), p_wann,
          case when p_wann = 'termin' then p_termin end,
          v_pref, case when v_pref is not null then now() + interval '5 minutes' end, v_pref is null,
          case when nullif(trim(p_ziel),'') is not null and p_ziel_km between 0 and 2000 then round(p_ziel_km, 1) end)
  returning requests.id, requests.nr into v_id, v_nr;

  insert into request_contacts (request_id, name, tel, mail)
  values (v_id, trim(p_name), trim(p_tel), left(nullif(trim(p_mail),''),120))
  returning request_contacts.token into v_token;

  return json_build_object('id', v_id, 'nr', v_nr, 'token', v_token);
end $$;

commit;

-- =====================================================================
-- KONTROL (isteğe bağlı, istersen sonra çalıştır):
--
--   select firma, urlaub_von, urlaub_bis,
--          public.im_urlaub(urlaub_von, urlaub_bis) as su_an_tatilde
--   from public.drivers order by firma;
-- =====================================================================
