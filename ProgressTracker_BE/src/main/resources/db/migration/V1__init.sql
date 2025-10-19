-- V1__init.sql
-- Progress Tracker: initial schema
-- Postgres 13+

-- ==============
-- EXTENSIONS
-- ==============
create extension if not exists pgcrypto;         -- gen_random_uuid()
create extension if not exists btree_gin;        -- pro některé GIN optimalizace (volitelné)
create extension if not exists pg_trgm;          -- volitelné pro vyhledávání
-- Full-text extension není nutná, je built-in

-- ==============
-- SCHEMA (volitelné)
-- ==============
-- create schema if not exists app;
-- set search_path to app, public;

-- ==============
-- ENUM TYPES
-- ==============
do $$
begin
  if not exists (select 1 from pg_type where typname = 'project_status') then
    create type project_status as enum ('active', 'archived');
  end if;
  if not exists (select 1 from pg_type where typname = 'goal_status') then
    create type goal_status as enum ('open', 'done', 'dropped');
  end if;
end$$;

-- ==============
-- USERS (volitelné)
-- ==============
-- Pokud používáš Supabase, můžeš nechat referenci na auth.users
-- a tuto tabulku nevytvářet. Pak změň FK níže na "references auth.users(id)".
create table if not exists app_user (
  id uuid primary key default gen_random_uuid(),
  email text unique,
  display_name text,
  created_at timestamptz not null default now()
);

-- ==============
-- PROJECTS
-- ==============
create table if not exists project (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  name text not null,
  color text,
  icon text,
  status project_status not null default 'active',
  last_activity_at timestamptz,
  created_at timestamptz not null default now(),
  archived_at timestamptz,
  constraint fk_project_user
    foreign key (user_id) references app_user(id) on delete cascade
    -- Pokud používáš Supabase auth:
    -- references auth.users(id) on delete cascade
);

create index if not exists idx_project_user on project(user_id);
create index if not exists idx_project_status on project(status);

-- ==============
-- LONG-TERM OBJECTIVE
-- ==============
create table if not exists long_term_objective (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references project(id) on delete cascade,
  title text not null,
  description text,
  target_date date,
  metric_text text,
  created_at timestamptz not null default now(),
  archived_at timestamptz
);

create index if not exists idx_lto_project on long_term_objective(project_id);

-- ==============
-- WEEKLY CYCLE
-- ==============
create table if not exists weekly_cycle (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references project(id) on delete cascade,
  iso_year int not null,
  iso_week int not null,
  start_date date not null,
  end_date date not null,
  review_comment text,
  velocity_sum_cached int not null default 0,             -- denorm cache
  completion_pct_cached numeric(5,2) not null default 0,  -- denorm cache 0..100
  created_at timestamptz not null default now(),
  closed_at timestamptz,
  constraint uq_week unique (project_id, iso_year, iso_week),
  constraint chk_week_bounds check (start_date <= end_date),
  -- start_date = pondělí, end_date = neděle (ISO)
  constraint chk_week_is_monday check (extract(isodow from start_date) = 1),
  constraint chk_week_is_sunday check (extract(isodow from end_date) = 7)
);

create index if not exists idx_weekly_cycle_project_desc on weekly_cycle(project_id, iso_year desc, iso_week desc);

-- ==============
-- WEEKLY GOAL
-- ==============
create table if not exists weekly_goal (
  id uuid primary key default gen_random_uuid(),
  weekly_cycle_id uuid not null references weekly_cycle(id) on delete cascade,
  title text not null,
  description text,
  points int,
  priority smallint,
  status goal_status not null default 'open',
  carried_over_from_goal_id uuid,
  done_at timestamptz,
  created_at timestamptz not null default now(),
  constraint fk_carry_over
    foreign key (carried_over_from_goal_id) references weekly_goal(id) on delete set null
);

create index if not exists idx_goal_cycle on weekly_goal(weekly_cycle_id);
create index if not exists idx_goal_cycle_status on weekly_goal(weekly_cycle_id, status);

-- ==============
-- DAILY LOG
-- ==============
create table if not exists daily_log (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references project(id) on delete cascade,
  date date not null,
  minutes int,
  note text,
  external_link text,
  created_at timestamptz not null default now()
);

create index if not exists idx_daily_log_project_date on daily_log(project_id, date);

-- Fulltext index (simple dictionary). Později můžeš měnit konfiguraci.
-- POZOR: GIN na funkci nejde vytvořit, musíme uložit tsvector do generovaného sloupce (viz níže).
alter table daily_log
  add column if not exists note_tsv tsvector generated always as (to_tsvector('simple', coalesce(note, ''))) stored;

create index if not exists idx_daily_log_note_tsv on daily_log using gin (note_tsv);

-- ==============
-- TAGS
-- ==============
create table if not exists tag (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  name text not null,
  color text,
  created_at timestamptz not null default now(),
  constraint fk_tag_user
    foreign key (user_id) references app_user(id) on delete cascade
    -- u Supabase: references auth.users(id) on delete cascade
);

create unique index if not exists uq_tag_user_name on tag(user_id, name);

create table if not exists daily_log_tag (
  daily_log_id uuid not null references daily_log(id) on delete cascade,
  tag_id uuid not null references tag(id) on delete cascade,
  primary key (daily_log_id, tag_id)
);

-- ==============
-- HELPER FUNCTIONS
-- ==============

-- Funkce: přepočítá velocity a completion % pro daný weekly_cycle
create or replace function recompute_week_caches(p_cycle_id uuid)
returns void
language plpgsql
as $$
declare
  v_done int;
  v_total int;
  v_velocity int;
begin
  select
    coalesce(sum(case when status='done' then 1 else 0 end),0),
    coalesce(sum(case when status in ('open','done','dropped') then 1 else 0 end),0),
    coalesce(sum(case when status='done' and points is not null then points else 0 end),0)
  into v_done, v_total, v_velocity
  from weekly_goal
  where weekly_cycle_id = p_cycle_id;

  update weekly_cycle
  set velocity_sum_cached = v_velocity,
      completion_pct_cached = case when v_total > 0 then round(100.0 * v_done / v_total, 2) else 0 end
  where id = p_cycle_id;
end;
$$;

-- Funkce: po insertu daily_log aktualizuje last_activity_at projektu
create or replace function touch_project_activity_from_log()
returns trigger
language plpgsql
as $$
begin
  update project
     set last_activity_at = greatest(coalesce(last_activity_at, '-infinity'::timestamptz), now())
   where id = new.project_id;
  return new;
end;
$$;

-- Funkce: při změně cíle na 'done' nebo naopak přepočítá cache + dotkne se aktivity projektu
create or replace function touch_and_recompute_from_goal()
returns trigger
language plpgsql
as $$
declare
  v_project_id uuid;
begin
  -- Najdeme project_id přes cycle
  select project_id into v_project_id from weekly_cycle where id = coalesce(new.weekly_cycle_id, old.weekly_cycle_id);

  if tg_op in ('INSERT','UPDATE','DELETE') then
    perform recompute_week_caches(coalesce(new.weekly_cycle_id, old.weekly_cycle_id));
  end if;

  if v_project_id is not null then
    update project
       set last_activity_at = greatest(coalesce(last_activity_at, '-infinity'::timestamptz), now())
     where id = v_project_id;
  end if;

  if tg_op = 'INSERT' then
    return new;
  elsif tg_op = 'UPDATE' then
    return new;
  else
    return old;
  end if;
end;
$$;

-- Pomocná funkce: idempotentně vytvoří weekly_cycle pro daný projekt a datum
-- Pozn.: výpočet ISO týdne provádíme v DB; start = pondělí, end = neděle dle ISO.
create or replace function get_or_create_weekly_cycle(p_project_id uuid, p_date date)
returns uuid
language plpgsql
as $$
declare
  v_year int := extract(isoyear from p_date);
  v_week int := extract(week    from p_date); -- ISO-week
  v_cycle_id uuid;
  v_start date;
  v_end date;
begin
  -- Spočítáme pondělí a neděli daného ISO týdne:
  -- (isodow: 1=Mon..7=Sun)
  v_start := p_date - ((extract(isodow from p_date)::int) - 1);
  v_end   := v_start + 6;

  select id into v_cycle_id
    from weekly_cycle
   where project_id = p_project_id
     and iso_year = v_year
     and iso_week = v_week;

  if v_cycle_id is not null then
    return v_cycle_id;
  end if;

  insert into weekly_cycle (project_id, iso_year, iso_week, start_date, end_date)
  values (p_project_id, v_year, v_week, v_start, v_end)
  returning id into v_cycle_id;

  return v_cycle_id;
end;
$$;

-- ==============
-- TRIGGERS
-- ==============

-- 1) denní log → dotknout se aktivity projektu (last_activity_at)
drop trigger if exists trg_touch_project_from_log on daily_log;
create trigger trg_touch_project_from_log
after insert on daily_log
for each row
execute function touch_project_activity_from_log();

-- 2) weekly_goal změny → přepočet cache týdne + dotknout se aktivity
drop trigger if exists trg_recompute_goal_ins on weekly_goal;
create trigger trg_recompute_goal_ins
after insert on weekly_goal
for each row
execute function touch_and_recompute_from_goal();

drop trigger if exists trg_recompute_goal_upd on weekly_goal;
create trigger trg_recompute_goal_upd
after update on weekly_goal
for each row
execute function touch_and_recompute_from_goal();

drop trigger if exists trg_recompute_goal_del on weekly_goal;
create trigger trg_recompute_goal_del
after delete on weekly_goal
for each row
execute function touch_and_recompute_from_goal();

-- ==============
-- VIEWS (volitelné)
-- ==============
-- Přehled "aktuální týden projektu"
create or replace view v_project_current_cycle as
select
  p.id as project_id,
  wc.id as cycle_id,
  wc.iso_year, wc.iso_week,
  wc.start_date, wc.end_date,
  wc.velocity_sum_cached, wc.completion_pct_cached
from project p
left join lateral (
  select *
  from weekly_cycle wc1
  where wc1.project_id = p.id
  order by wc1.iso_year desc, wc1.iso_week desc
  limit 1
) wc on true;

-- ==============
-- BASIC CHECKS
-- ==============
-- Pro jistotu jednoduchá kontrola hodnot enumů (DB to stejně hlídá přes typy)
-- a hranice procent v cache:
alter table weekly_cycle
  add constraint chk_completion_pct_range check (completion_pct_cached >= 0 and completion_pct_cached <= 100);
