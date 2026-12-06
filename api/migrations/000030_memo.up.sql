-- 自由メモ（要件 G-01 / #414）。1 枚だけなので 1 行のテーブルにする。
--
-- 行が無い状態を「まだ書いていない」とする。GET は空文字を返す。
create table memo (
  id         boolean     primary key default true check (id),
  body       text        not null check (char_length(body) <= 20000),
  updated_at timestamptz not null default now()
);

comment on table memo is '自由メモ。1 行だけ（#414）';

-- PostgREST の入口を二重に塞ぐ（000012 / #150）
alter table public.memo enable row level security;
