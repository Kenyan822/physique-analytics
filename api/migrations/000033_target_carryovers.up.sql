-- 目標から引いた前日の超過分（要件 N-10 / #427）。
--
-- **食事の記録には足さない。** 記録として足すと TDEE の推定と分析が二重に数える。
-- 引いた量はボタンを押した時点の値で持つ（前日の記録を後から直しても変わらない）。
create table target_carryovers (
  date       date        primary key,
  kcal       real        not null check (kcal >= 0),
  protein_g  real        not null check (protein_g >= 0),
  fat_g      real        not null check (fat_g >= 0),
  carb_g     real        not null check (carb_g >= 0),
  created_at timestamptz not null default now()
);

comment on table target_carryovers is 'その日の目標から引いた前日の超過分（#427）';

-- PostgREST の入口を二重に塞ぐ（000012 / #150）
alter table public.target_carryovers enable row level security;
