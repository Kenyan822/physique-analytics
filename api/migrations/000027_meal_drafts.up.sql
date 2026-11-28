-- 食事の下書き（要件 N-06 / ADR-0019）。
--
-- 写真と一言から、エージェントが非同期に提案を作る。**提案はそのまま記録しない。**
-- 利用者が確定したときに meals に書き、meals.draft_id で出所を辿れるようにする。

create table meal_drafts (
  id               uuid        primary key default gen_random_uuid(),
  -- 食べた日時（JST・ADR-0013）。写真の EXIF から取り、無ければ送信時刻
  date             date        not null,
  at               text        check (at ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'),

  -- 端末が周辺から引いた店の候補（近い順）。**緯度経度は持たない**（N-08 の方針）
  place_candidates text[]      not null default '{}'
                               check (cardinality(place_candidates) <= 10),
  -- エージェントが特定した店。search_meals_at_place が引く
  place            text        check (place is null or length(place) <= 100),

  -- pending: 推定待ち / running: 推定中 / proposed: 確認待ち / failed: 推定に失敗
  -- confirmed: 記録済み / discarded: 破棄
  status           text        not null default 'pending'
                               check (status in ('pending', 'running', 'proposed', 'failed',
                                                 'confirmed', 'discarded')),
  proposal         jsonb,
  error            text,
  -- 修正文が来たら、このセッションを --resume で続きから再開する
  agent_session_id text,

  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

-- 確認待ちの一覧と、ジョブの取り出しに使う
create index meal_drafts_open_idx on meal_drafts (created_at)
  where status in ('pending', 'running', 'proposed', 'failed');

create table meal_draft_photos (
  id          uuid        primary key default gen_random_uuid(),
  draft_id    uuid        not null references meal_drafts (id) on delete cascade,
  -- 送られてきた順。エージェントへの指示でも提案でも、この番号で写真を指す
  position    integer     not null check (position >= 0),
  object_key  text        not null,
  mime_type   text        not null,
  taken_at    timestamptz,
  unique (draft_id, position)
);

-- 撮影時の一言と、提案への修正文。**どちらもエージェントへの追加情報で、区別しない。**
-- 修正文は後から精度を評価する材料にもなる
create table meal_draft_messages (
  id          uuid        primary key default gen_random_uuid(),
  draft_id    uuid        not null references meal_drafts (id) on delete cascade,
  body        text        not null check (length(body) between 1 and 1000),
  -- エージェントに渡した時刻。null の行が次の推定で渡される
  consumed_at timestamptz,
  created_at  timestamptz not null default now()
);

create index meal_draft_messages_draft_idx on meal_draft_messages (draft_id, created_at);

-- チェーン店の栄養成分表。**上書きせず履歴で持つ。** 新商品と改定に追随するため、
-- エージェントは取得日を見て取りに行き直す。食べた日に有効だった表も引ける
create table chain_menus (
  id          uuid        primary key default gen_random_uuid(),
  chain       text        not null check (length(chain) between 1 and 100),
  source_urls text[]      not null default '{}',
  items       jsonb       not null check (jsonb_typeof(items) = 'array'),
  fetched_at  timestamptz not null default now()
);

create index chain_menus_chain_idx on chain_menus (chain, fetched_at desc);

alter table meals add column draft_id uuid references meal_drafts (id) on delete set null;

create index meals_draft_id_idx on meals (draft_id) where draft_id is not null;

-- PostgREST から見えないようにする（CLAUDE.md / #150）
alter table meal_drafts enable row level security;
alter table meal_draft_photos enable row level security;
alter table meal_draft_messages enable row level security;
alter table chain_menus enable row level security;
