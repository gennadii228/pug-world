-- PUG WORLD 3.2 Online — additive migration.
-- Creates isolated online-economy tables; does not alter or import localStorage saves.
-- Run this file once as the Supabase SQL editor's postgres role.

begin;

create table if not exists public.pug_world_business_catalog (
  business_id smallint primary key check (business_id between 0 and 19),
  slug text not null unique,
  name text not null,
  price numeric(30,0) not null check (price > 0),
  base_income numeric(30,0) not null check (base_income >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- Values are server-owned and correspond to the existing 20-business catalog.
-- On reruns, existing catalog rows are left untouched.
insert into public.pug_world_business_catalog (business_id, slug, name, price, base_income) values
 (0,'coffee-shop','Кофейня',300,50),
 (1,'clothing-store','Магазин одежды',1200,200),
 (2,'restaurant','Ресторан',3500,600),
 (3,'it-company','IT-компания',10000,1800),
 (4,'skyscraper','Небоскрёб',50000,8500),
 (5,'game-studio','Игровая студия',250000,45000),
 (6,'hotel','Отель',1000000,200000),
 (7,'bakery','Кондитерская',450,75),
 (8,'flower-shop','Цветочная лавка',850,130),
 (9,'bookshop','Книжный магазин',2200,360),
 (10,'cinema','Кинотеатр',6500,1100),
 (11,'fitness-club','Фитнес-клуб',15000,2600),
 (12,'pet-shop','Зоомагаз��н',32000,5200),
 (13,'taxi-fleet','Такси-парк',80000,13000),
 (14,'art-gallery','Арт-галерея',180000,30000),
 (15,'pizzeria','Пиццерия',420000,72000),
 (16,'airline','Авиакомпания',2200000,420000),
 (17,'spaceport','Космопорт',12000000,2300000),
 (18,'jewellery-house','Ювелирный дом',70000000,14000000),
 (19,'pug-empire','Империя PUG',500000000,100000000)
on conflict (business_id) do nothing;

-- A new server profile starts with this server-defined balance. No browser balance
-- is accepted or imported. Existing local pugworld-v1 data remains untouched.
create table if not exists public.pug_world_players (
  telegram_id bigint primary key check (telegram_id > 0),
  balance numeric(30,0) not null default 500 check (balance >= 0),
  last_accrued_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.pug_world_player_businesses (
  telegram_id bigint not null references public.pug_world_players(telegram_id) on delete cascade,
  business_id smallint not null references public.pug_world_business_catalog(business_id),
  level smallint not null default 0 check (level between 0 and 10),
  purchased_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (telegram_id, business_id)
);

-- Durable idempotency records. Fingerprint prevents reusing a request UUID for a
-- different action. They are intentionally retained (do not purge casually).
create table if not exists public.pug_world_requests (
  telegram_id bigint not null references public.pug_world_players(telegram_id) on delete cascade,
  request_id uuid not null,
  action text not null,
  business_id smallint,
  response jsonb not null,
  created_at timestamptz not null default now(),
  primary key (telegram_id, request_id)
);

create table if not exists public.pug_world_ledger (
  ledger_id bigint generated always as identity primary key,
  telegram_id bigint not null references public.pug_world_players(telegram_id) on delete cascade,
  event_type text not null check (event_type in ('offline_income','business_purchase','business_upgrade')),
  delta numeric(30,0) not null,
  balance_after numeric(30,0) not null check (balance_after >= 0),
  request_id uuid,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create unique index if not exists pug_world_ledger_request_once
  on public.pug_world_ledger(telegram_id, request_id)
  where request_id is not null;
create index if not exists pug_world_ledger_player_recent
  on public.pug_world_ledger(telegram_id, created_at desc);

alter table public.pug_world_business_catalog enable row level security;
alter table public.pug_world_players enable row level security;
alter table public.pug_world_player_businesses enable row level security;
alter table public.pug_world_requests enable row level security;
alter table public.pug_world_ledger enable row level security;

revoke all on public.pug_world_business_catalog, public.pug_world_players,
  public.pug_world_player_businesses, public.pug_world_requests,
  public.pug_world_ledger from public, anon, authenticated;
grant all on public.pug_world_business_catalog, public.pug_world_players,
  public.pug_world_player_businesses, public.pug_world_requests,
  public.pug_world_ledger to service_role;
grant usage, select on sequence public.pug_world_ledger_ledger_id_seq to service_role;

create or replace function public.pug_world_execute(
  p_telegram_id bigint,
  p_action text,
  p_business_id integer default null,
  p_request_id uuid default null
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_player public.pug_world_players%rowtype;
  v_catalog public.pug_world_business_catalog%rowtype;
  v_cached public.pug_world_requests%rowtype;
  v_now timestamptz := clock_timestamp();
  v_periods bigint := 0;
  v_income numeric(30,0) := 100;
  v_accrual numeric(30,0) := 0;
  v_cost numeric(30,0) := 0;
  v_balance numeric(30,0);
  v_level integer := 1;
  v_owned_count integer := 0;
  v_upgrade_total integer := 0;
  v_businesses jsonb := '[]'::jsonb;
  v_result jsonb;
  v_is_mutation boolean;
begin
  if p_telegram_id is null or p_telegram_id <= 0 then
    raise exception 'invalid_player' using errcode = '22023';
  end if;
  if p_action not in ('get_player','buy_business','upgrade_business') then
    raise exception 'invalid_action' using errcode = '22023';
  end if;
  v_is_mutation := p_action in ('buy_business','upgrade_business');
  if v_is_mutation and (p_request_id is null or p_business_id is null or p_business_id < 0 or p_business_id > 19) then
    raise exception 'mutation_requires_request_id_and_valid_business_id' using errcode = '22023';
  end if;
  if not v_is_mutation and p_action = 'get_player' and (p_business_id is not null or p_request_id is not null) then
    raise exception 'invalid_read_parameters' using errcode = '22023';
  end if;

  -- A server-owned starting balance; never read browser/localStorage state.
  insert into public.pug_world_players (telegram_id) values (p_telegram_id)
    on conflict (telegram_id) do nothing;
  select * into v_player from public.pug_world_players
    where telegram_id = p_telegram_id for update;

  -- The player-row lock serializes all this player's mutations. Check replay
  -- after taking it so a concurrent duplicate sees the committed original result.
  if v_is_mutation then
    select * into v_cached from public.pug_world_requests
      where telegram_id = p_telegram_id and request_id = p_request_id;
    if found then
      if v_cached.action <> p_action or v_cached.business_id <> p_business_id then
        raise exception 'idempotency_key_reused_for_different_operation' using errcode = '22023';
      end if;
      return v_cached.response;
    end if;
  end if;

  -- Credit every complete two-hour interval, including time spent offline.
  -- The remainder stays in last_accrued_at; no earned interval expires.
  select coalesce(sum(c.base_income * (1 + b.level * 0.45)), 0)
    into v_income
    from public.pug_world_player_businesses b
    join public.pug_world_business_catalog c using (business_id)
    where b.telegram_id = p_telegram_id and c.active;
  v_income := v_income + 100;
  v_periods := greatest(0, floor(extract(epoch from (v_now - v_player.last_accrued_at)) / 7200)::bigint);
  if v_periods > 0 then
    v_accrual := v_periods * v_income;
    update public.pug_world_players
      set balance = balance + v_accrual,
          last_accrued_at = last_accrued_at + (v_periods * interval '2 hours'),
          updated_at = v_now
      where telegram_id = p_telegram_id returning * into v_player;
    insert into public.pug_world_ledger(telegram_id,event_type,delta,balance_after,details)
      values (p_telegram_id,'offline_income',v_accrual,v_player.balance,
        jsonb_build_object('periods',v_periods,'income_per_period',v_income));
  end if;

  if p_action = 'buy_business' then
    select * into v_catalog from public.pug_world_business_catalog
      where business_id = p_business_id and active;
    if not found then
      v_result := jsonb_build_object('ok',false,'code','business_unavailable','message','Предприятие недоступно');
    elsif exists (select 1 from public.pug_world_player_businesses
                  where telegram_id=p_telegram_id and business_id=p_business_id) then
      v_result := jsonb_build_object('ok',false,'code','already_owned','message','Предприятие уже куплено');
    elsif v_player.balance < v_catalog.price then
      v_result := jsonb_build_object('ok',false,'code','insufficient_funds','message','Недостаточно монет');
    else
      v_balance := v_player.balance - v_catalog.price;
      insert into public.pug_world_player_businesses(telegram_id,business_id,level)
        values (p_telegram_id,p_business_id,0);
      update public.pug_world_players set balance=v_balance,updated_at=v_now
        where telegram_id=p_telegram_id returning * into v_player;
      insert into public.pug_world_ledger(telegram_id,event_type,delta,balance_after,request_id,details)
        values(p_telegram_id,'business_purchase',-v_catalog.price,v_balance,p_request_id,
          jsonb_build_object('business_id',p_business_id,'price',v_catalog.price));
      v_result := jsonb_build_object('ok',true,'code','business_purchased','message','Предприятие куплено');
    end if;
  elsif p_action = 'upgrade_business' then
    select * into v_catalog from public.pug_world_business_catalog
      where business_id = p_business_id and active;
    if not found then
      v_result := jsonb_build_object('ok',false,'code','business_unavailable','message','Предприятие недоступно');
    else
      perform 1 from public.pug_world_player_businesses
        where telegram_id=p_telegram_id and business_id=p_business_id for update;
      if not found then
        v_result := jsonb_build_object('ok',false,'code','not_owned','message','Сначала купите предприятие');
      else
        select level into v_level from public.pug_world_player_businesses
          where telegram_id=p_telegram_id and business_id=p_business_id;
        if v_level >= 10 then
          v_result := jsonb_build_object('ok',false,'code','max_level','message','Достигнут максимальный уровень');
        else
          v_cost := round(v_catalog.price * power(1.72::numeric, v_level + 1));
          if v_player.balance < v_cost then
            v_result := jsonb_build_object('ok',false,'code','insufficient_funds','message','Недостаточно монет');
          else
            v_balance := v_player.balance - v_cost;
            update public.pug_world_player_businesses set level=level+1,updated_at=v_now
              where telegram_id=p_telegram_id and business_id=p_business_id;
            update public.pug_world_players set balance=v_balance,updated_at=v_now
              where telegram_id=p_telegram_id returning * into v_player;
            insert into public.pug_world_ledger(telegram_id,event_type,delta,balance_after,request_id,details)
              values(p_telegram_id,'business_upgrade',-v_cost,v_balance,p_request_id,
                jsonb_build_object('business_id',p_business_id,'new_level',v_level+1,'price',v_cost));
            v_result := jsonb_build_object('ok',true,'code','business_upgraded','message','Предприятие улучшено','business_level',v_level+1);
          end if;
        end if;
      end if;
    end if;
  else
    v_result := jsonb_build_object('ok',true,'code','player_loaded','message','Данные игрока загружены');
  end if;

  select count(*)::integer, coalesce(sum(level),0)::integer
    into v_owned_count,v_upgrade_total
    from public.pug_world_player_businesses where telegram_id=p_telegram_id;
  v_level := least(100,1+floor((v_owned_count*2+v_upgrade_total)*1.25)::integer);
  select coalesce(jsonb_agg(jsonb_build_object('business_id',business_id,'level',level)
      order by business_id),'[]'::jsonb)
    into v_businesses from public.pug_world_player_businesses where telegram_id=p_telegram_id;
  select coalesce(sum(c.base_income*(1+b.level*0.45)),0)+100 into v_income
    from public.pug_world_player_businesses b
    join public.pug_world_business_catalog c using (business_id)
    where b.telegram_id=p_telegram_id and c.active;

  v_result := v_result || jsonb_build_object(
    'player',jsonb_build_object('telegram_id',p_telegram_id,'balance',v_player.balance,
      'level',v_level,'income_per_period',v_income,'last_accrued_at',v_player.last_accrued_at,
      'businesses',v_businesses),
    'server_time',v_now);
  if v_is_mutation then
    insert into public.pug_world_requests(telegram_id,request_id,action,business_id,response)
      values(p_telegram_id,p_request_id,p_action,p_business_id,v_result);
  end if;
  return v_result;
end;
$function$;

revoke all on function public.pug_world_execute(bigint,text,integer,uuid) from public, anon, authenticated;
grant execute on function public.pug_world_execute(bigint,text,integer,uuid) to service_role;

commit;
