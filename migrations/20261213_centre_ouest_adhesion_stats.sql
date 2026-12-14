-- UNSA Énergies : région Centre-Ouest, type d'adhésion (simple / double), statistiques de fréquentation

-- ══ 1. Région Centre-Ouest = Bretagne + Pays de la Loire + Centre-Val de Loire ══
insert into public.unsa_regions (name, email, team, sort)
select 'Centre-Ouest', 'contact.centre-ouest@unsa-energies.test', team, 2
from public.unsa_regions where name = 'Bretagne'
on conflict (name) do nothing;
update public.unsa_actus set region = 'Centre-Ouest' where region in ('Bretagne','Pays de la Loire','Centre-Val de Loire');
update public.unsa_profiles set agence = 'Centre-Ouest'
  where agence in ('Bretagne','Pays de la Loire','Centre-Val de Loire','Île et Armor','Ille et Armor');
update public.unsa_adhesion_requests set formule = 'Centre-Ouest'
  where kind = 'compte' and formule in ('Bretagne','Pays de la Loire','Centre-Val de Loire');
delete from public.unsa_regions where name in ('Bretagne','Pays de la Loire','Centre-Val de Loire');
-- Ordre d'affichage
update public.unsa_regions r set sort = o.s from (values
  ('Auvergne-Rhône-Alpes',0),('Bourgogne-Franche-Comté',1),('Centre-Ouest',2),('Corse',3),('Grand Est',4),
  ('Hauts-de-France',5),('Île-de-France',6),('Normandie',7),('Nouvelle-Aquitaine',8),('Occitanie',9),
  ('Provence-Alpes-Côte d''Azur',10),('Guadeloupe',11),('Guyane',12),('Martinique',13),('Mayotte',14),('La Réunion',15)
) as o(n, s) where r.name = o.n;

-- ══ 2. Type d'adhésion : simple (UNSA) ou double (Alliance CFE UNSA, deux cartes) ══
alter table public.unsa_members add column if not exists adhesion_type text;
alter table public.unsa_members drop constraint if exists members_adhesion_type;
alter table public.unsa_members add constraint members_adhesion_type check (adhesion_type in ('simple','double'));
comment on column public.unsa_members.adhesion_type is 'simple = UNSA seule ; double = Alliance CFE UNSA (deux cartes) ; null = non renseigné';

-- Une demande d'adhésion déposée sur le site est toujours une adhésion simple
create or replace function public.unsa_process_adhesion(p_id uuid, p_approve boolean) returns void
language plpgsql security definer set search_path = public as $$
declare r unsa_adhesion_requests;
begin
  if not public.unsa_is_admin() then raise exception 'Accès refusé'; end if;
  update unsa_adhesion_requests
     set status = case when p_approve then 'approved' else 'declined' end,
         processed_at = now(), processed_by = auth.uid()
   where id = p_id and status = 'pending'
  returning * into r;
  if not found then raise exception 'Demande introuvable ou déjà traitée'; end if;
  if r.kind = 'compte' then
    if p_approve then
      update unsa_profiles set adherent_verified = true, is_adherent = true where id = r.user_id;
    end if;
  elsif p_approve and not exists (select 1 from unsa_members where email_norm = lower(trim(r.email))) then
    insert into unsa_members (nom_complet, situation, portable, email, fonction, adhesion_type)
    values (upper(r.nom) || ' ' || r.prenom, 'Adhérent', r.telephone, lower(trim(r.email)), r.statut_pro, 'simple');
  end if;
end;
$$;

-- ══ 3. Statistiques de fréquentation (mesure d'audience anonyme) ══
-- Aucune adresse IP ni donnée personnelle : un identifiant aléatoire par appareil et par visite.
create table if not exists public.unsa_analytics (
  id bigserial primary key,
  created_at timestamptz not null default now(),
  visitor_id text not null,
  session_id text not null,
  event text not null,
  target text,
  label text,
  region text,
  device text,
  is_member boolean not null default false
);
create index if not exists unsa_analytics_created_idx on public.unsa_analytics(created_at);
create index if not exists unsa_analytics_event_idx on public.unsa_analytics(event, created_at);
alter table public.unsa_analytics enable row level security;
drop policy if exists analytics_admin_select on public.unsa_analytics;
create policy analytics_admin_select on public.unsa_analytics for select using (public.unsa_is_admin());

-- Enregistrement par lots depuis le site (seule porte d'entrée, contrôlée)
create or replace function public.unsa_track(p_events jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare e jsonb; n int := 0;
begin
  if jsonb_typeof(p_events) <> 'array' then return; end if;
  for e in select * from jsonb_array_elements(p_events) loop
    n := n + 1;
    exit when n > 30;
    continue when coalesce(e->>'event','') !~ '^[a-z_]{2,30}$'
               or coalesce(e->>'visitor_id','') !~ '^[A-Za-z0-9-]{8,64}$'
               or coalesce(e->>'session_id','') !~ '^[A-Za-z0-9-]{8,64}$';
    insert into unsa_analytics (visitor_id, session_id, event, target, label, region, device, is_member)
    values (e->>'visitor_id', e->>'session_id', e->>'event',
            left(e->>'target', 80), left(e->>'label', 160), left(e->>'region', 60),
            case when e->>'device' in ('mobile','desktop','app') then e->>'device' end,
            coalesce((e->>'is_member')::boolean, false));
  end loop;
end;
$$;
grant execute on function public.unsa_track(jsonb) to anon, authenticated;

-- Tableau de bord (admin) : agrégats sur la période demandée ; purge des données de plus de 13 mois
create or replace function public.unsa_stats(p_days int default 30) returns jsonb
language plpgsql security definer set search_path = public as $$
declare since timestamptz := now() - make_interval(days => greatest(1, least(p_days, 400)));
        res jsonb;
begin
  if not public.unsa_is_admin() then raise exception 'Accès refusé'; end if;
  delete from unsa_analytics where created_at < now() - interval '13 months';
  with a as (select * from unsa_analytics where created_at >= since)
  select jsonb_build_object(
    'visits',        (select count(distinct session_id) from a),
    'visitors',      (select count(distinct visitor_id) from a),
    'returning',     (select count(*) from (select visitor_id from a group by visitor_id having count(distinct session_id) > 1) x),
    'pageviews',     (select count(*) from a where event = 'page'),
    'member_visits', (select count(distinct session_id) from a where is_member),
    'per_day',       (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'visits', v, 'visitors', u) order by d), '[]')
                      from (select (created_at at time zone 'Europe/Paris')::date d, count(distinct session_id) v, count(distinct visitor_id) u
                            from a group by 1) t),
    'events',        (select coalesce(jsonb_object_agg(event, n), '{}') from (select event, count(*) n from a group by event) t),
    'pages',         (select coalesce(jsonb_agg(jsonb_build_object('k', target, 'n', n) order by n desc), '[]')
                      from (select target, count(*) n from a where event = 'page' group by target) t),
    'top_actus',     (select coalesce(jsonb_agg(jsonb_build_object('k', label, 'n', n) order by n desc), '[]')
                      from (select label, count(*) n from a where event = 'actu_open' group by label order by n desc limit 10) t),
    'ieg',           (select coalesce(jsonb_agg(jsonb_build_object('k', target, 'n', n) order by n desc), '[]')
                      from (select target, count(*) n from a where event = 'ieg_click' group by target) t),
    'contact',       (select coalesce(jsonb_agg(jsonb_build_object('k', target, 'n', n) order by n desc), '[]')
                      from (select coalesce(target,'?') target, count(*) n from a where event in ('contact_open','contact_send') group by 1) t),
    'regions',       (select coalesce(jsonb_agg(jsonb_build_object('k', region, 'n', n) order by n desc), '[]')
                      from (select coalesce(r,'Non renseignée') region, count(*) n
                            from (select visitor_id, (array_agg(region order by created_at desc) filter (where region is not null))[1] r
                                  from a group by visitor_id) v group by 1) t),
    'devices',       (select coalesce(jsonb_agg(jsonb_build_object('k', device, 'n', n) order by n desc), '[]')
                      from (select coalesce(device,'?') device, count(distinct session_id) n from a group by 1) t),
    'hours',         (select coalesce(jsonb_agg(jsonb_build_object('h', h, 'n', n) order by h), '[]')
                      from (select extract(hour from created_at at time zone 'Europe/Paris')::int h, count(distinct session_id) n
                            from a where event = 'visit' group by 1) t)
  ) into res;
  return res;
end;
$$;
revoke all on function public.unsa_stats(int) from public, anon;
grant execute on function public.unsa_stats(int) to authenticated;
