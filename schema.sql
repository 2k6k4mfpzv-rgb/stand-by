-- Herbstmarkt Kasse: Datenbank (Supabase). Einmal im SQL-Editor ausführen.
-- Der Stand-Code schützt die Daten: Nur Geräte mit dem richtigen Code können lesen und schreiben.

create table config (code text not null);
alter table config enable row level security;  -- für die App unsichtbar

create table products (
  id bigint generated always as identity primary key,
  name text not null,
  price numeric(6,2) not null default 0,
  station text not null check (station in ('crepe','popcorn')),
  sort int not null default 0
);

create table orders (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  items jsonb not null,
  total numeric(8,2) not null,
  cancelled boolean not null default false,
  crepe_done_at timestamptz,
  popcorn_done_at timestamptz
);

create function stand_code_ok() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from config
    where code = current_setting('request.headers', true)::json->>'x-stand-code');
$$;

alter table products enable row level security;
alter table orders enable row level security;
create policy stand on products for all to anon using (stand_code_ok()) with check (stand_code_ok());
create policy stand on orders for all to anon using (stand_code_ok()) with check (stand_code_ok());

-- Alle Bestellungen löschen und Nummern wieder bei 1 starten (Knopf in „Sorten“)
create function reset_orders() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not stand_code_ok() then raise exception 'Stand-Code falsch'; end if;
  truncate orders restart identity;
end $$;

-- Rechte: Die App (Rolle anon) darf nur an Sorten und Bestellungen, nie an den Code
revoke all on config from anon, authenticated;
grant select, insert, update, delete on products, orders to anon;
grant execute on function stand_code_ok(), reset_orders() to anon;

-- Wechselgeld am Anfang (eine Zeile, ergänzt 20.11.2026)
create table settings (id int primary key default 1 check (id = 1), float numeric(8,2) not null default 0);
alter table settings enable row level security;
create policy stand on settings for all to anon using (stand_code_ok()) with check (stand_code_ok());
grant select, update on settings to anon;
insert into settings default values;

-- Bestellung an den Kunden ausgegeben (ergänzt 20.11.2026)
alter table orders add column handed_out_at timestamptz;

-- Lösch-Code für „Alle Bestellungen löschen“ (ergänzt 20.11.2026, ersetzt reset_orders() ohne Code)
alter table config add column admin_code text;
drop function reset_orders();
create function reset_orders(admin text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not stand_code_ok() then raise exception 'Stand-Code falsch'; end if;
  if admin is distinct from (select admin_code from config limit 1) then raise exception 'Lösch-Code falsch'; end if;
  truncate orders restart identity;
end $$;
grant execute on function reset_orders(text) to anon;
-- update config set admin_code = 'DEIN-LÖSCH-CODE';

-- Stand-Code festlegen (nicht hier im Code speichern, beim Ausführen eintragen):
-- insert into config values ('DEIN-CODE');

-- Stand-by (17.12.2026): Station „direkt“ = liegt fertig da, geht ohne Station an der Kasse raus
alter table products drop constraint products_station_check;
alter table products add constraint products_station_check check (station in ('direkt','crepe','popcorn'));
alter table products alter column station set default 'direkt';

-- ============================================================================
-- Stand-by Stufe 1 „Allzweck“ (18.12.2026)
-- Nur Ergänzungen: Die alte Version (bis 15) läuft damit unverändert weiter.
-- Die alten Spalten (products.station, orders.crepe_done_at/popcorn_done_at)
-- bleiben vorerst stehen und werden ganz unten erst nach dem Merge entfernt.
-- ============================================================================

-- Stationen frei anlegen statt fest „crepe“/„popcorn“. „direkt“ ist keine Zeile, sondern Standard (leer).
create table stations (
  id bigint generated always as identity primary key,
  name text not null,
  sort int not null default 0,
  legacy text unique            -- alter Schlüssel (crepe/popcorn), nur für die Umstellung
);
alter table stations enable row level security;
create policy stand on stations for all to anon using (stand_code_ok()) with check (stand_code_ok());
grant select, insert, update, delete on stations to anon;

alter table products add column station_id bigint references stations(id) on delete set null;  -- leer = direkt
alter table products add column color text;                                                     -- Farbe der Kachel
alter table orders add column done jsonb not null default '{}';     -- {Stations-ID: Zeitpunkt „Fertig“}
alter table settings add column counted numeric(8,2);               -- gezähltes Geld beim Kassenabschluss
alter table settings add column donations boolean not null default true;  -- Spenden-Knopf an der Kasse

-- Bisherige Stationen übernehmen (nur die, die wirklich vorkommen), Namen wie in Version 15
insert into stations (name, sort, legacy)
select v.name, v.sort, v.legacy from (values ('Kuchen', 1, 'crepe'), ('Getränke', 2, 'popcorn')) v(name, sort, legacy)
where exists (select 1 from products where station = v.legacy)
   or exists (select 1 from orders, jsonb_array_elements(items) i where i->>'station' = v.legacy);
update products p set station_id = s.id from stations s where s.legacy = p.station;

-- Bestellungen: Stations-ID in jede Zeile schreiben (das Alte bleibt drin) und „Fertig“ nach done übernehmen
update orders o set items = coalesce((
  select jsonb_agg(case when s.id is null then x.i else x.i || jsonb_build_object('sid', s.id) end order by x.n)
  from jsonb_array_elements(o.items) with ordinality x(i, n) left join stations s on s.legacy = x.i->>'station'), o.items);
update orders o set done = o.done || jsonb_build_object(s.id::text, o.crepe_done_at)
  from stations s where s.legacy = 'crepe' and o.crepe_done_at is not null;
update orders o set done = o.done || jsonb_build_object(s.id::text, o.popcorn_done_at)
  from stations s where s.legacy = 'popcorn' and o.popcorn_done_at is not null;

-- Alles in EINER Abfrage holen (statt vier). Falscher Stand-Code: leere Antwort.
create function stand_state() returns json
language sql stable security definer set search_path = public as $$
  select case when stand_code_ok() then json_build_object(
    'stations', (select coalesce(json_agg(s order by s.sort, s.id), '[]') from (select id, name, sort from stations) s),
    'products', (select coalesce(json_agg(p order by p.sort, p.id), '[]') from (select id, name, price, station_id, color, sort from products) p),
    'orders',   (select coalesce(json_agg(o order by o.id), '[]') from (select id, created_at, items, total, cancelled, done, handed_out_at from orders) o),
    'settings', (select row_to_json(x) from (select float, counted, donations from settings where id = 1) x)
  ) end;
$$;

-- Station „Fertig“ setzen oder zurückholen. Als Funktion, damit zwei Stationen sich nicht gegenseitig überschreiben.
create function set_done(p_order bigint, p_station bigint, p_val boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not stand_code_ok() then raise exception 'Stand-Code falsch'; end if;
  if p_val then
    update orders set done = done || jsonb_build_object(p_station::text, now()) where id = p_order;
  else
    update orders set done = done - p_station::text, handed_out_at = null where id = p_order;
  end if;
end $$;
grant execute on function stand_state(), set_done(bigint, bigint, boolean) to anon;

-- Alle Bestellungen löschen setzt jetzt auch das gezählte Geld zurück (gleicher Aufruf wie bisher)
create or replace function reset_orders(admin text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not stand_code_ok() then raise exception 'Stand-Code falsch'; end if;
  if admin is distinct from (select admin_code from config limit 1) then raise exception 'Lösch-Code falsch'; end if;
  truncate orders restart identity;
  update settings set counted = null where id = 1;
end $$;

-- ---------------------------------------------------------------------------
-- ERST NACH DEM MERGE von Stufe 1 (wenn keine alte Version mehr läuft), optional:
-- alter table orders drop column crepe_done_at, drop column popcorn_done_at;
-- alter table products drop column station;
-- alter table stations drop column legacy;
-- ---------------------------------------------------------------------------
