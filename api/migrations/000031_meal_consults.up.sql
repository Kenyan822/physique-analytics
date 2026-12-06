-- 残りの PFC からおすすめを AI に相談する（要件 N-09 / #423）。
--
-- 仕組みは食事の下書き（000027・ADR-0019）と同じ。利用者がメッセージを足すと
-- 返事待ちになり、ジョブのエージェントが返事を書く。

create table meal_consults (
  id               uuid        primary key default gen_random_uuid(),
  -- どの日の残りについての相談か（JST・ADR-0013）
  date             date        not null,
  -- 端末が周辺から引いた店の候補（近い順）。**緯度経度は持たない**（N-08 の方針）
  place_candidates text[]      not null default '{}'
                               check (cardinality(place_candidates) <= 10),
  -- pending: 返事待ち / running: 返事を書いている / answered: 返事済み / failed: 失敗
  status           text        not null default 'pending'
                               check (status in ('pending', 'running', 'answered', 'failed')),
  error            text,
  created_at       timestamptz not null default clock_timestamp(),
  updated_at       timestamptz not null default now()
);

-- ジョブの取り出しに使う
create index meal_consults_open_idx on meal_consults (created_at)
  where status in ('pending', 'running');

create table meal_consult_messages (
  id           uuid        primary key default gen_random_uuid(),
  consult_id   uuid        not null references meal_consults (id) on delete cascade,
  role         text        not null check (role in ('user', 'assistant')),
  body         text        not null check (length(body) between 1 and 4000),
  -- 利用者のメッセージ: 送った時点の残り PFC と食品マスタ。**後から目標や記録が
  -- 変わっても、そのとき何を前提に相談したかが残る**
  context      jsonb,
  -- エージェントの返事: 提案（品目・出所・PFC・合計）
  suggestions  jsonb,
  -- 利用者のメッセージをエージェントに渡した時刻。null の行が次の返事で渡される
  consumed_at  timestamptz,
  created_at   timestamptz not null default clock_timestamp()
);

create index meal_consult_messages_consult_idx on meal_consult_messages (consult_id, created_at);

-- PostgREST の入口を二重に塞ぐ（000012 / #150）
alter table public.meal_consults enable row level security;
alter table public.meal_consult_messages enable row level security;
