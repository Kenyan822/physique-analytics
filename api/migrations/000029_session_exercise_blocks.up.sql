-- 同じ日に同じ種目を別の塊（行）として並べられるようにする（#406）。
--
-- 000020 は `primary key (session_id, exercise_id)` で「同じ種目を1日に2回並べない」
-- にしていた。最初にベンチ、最後にもう一度軽くベンチ、が1つに混ざる。
-- 利用者の判断（2026-12-05）で、別の塊として残し、セットはどの塊かを持つ。
--
-- **既存のデータは落とさない。** 行は全部残して id を振り、セットは同じ日・同じ種目の
-- 行があればそれに埋める（今は1種目1行なので一意に決まる）。無ければ null のまま。

-- 1. 塊に id を持たせて主キーにする
alter table session_exercises add column id uuid not null default gen_random_uuid();
alter table session_exercises drop constraint session_exercises_pkey;
alter table session_exercises add primary key (id);

-- セットの複合外部キーの参照先。**セットの塊は同じセッション・同じ種目でなければならない**
-- ことを DB で保証する（別の日の塊や、ベンチのセットがスクワットの塊に入るのを防ぐ）
alter table session_exercises
  add constraint session_exercises_id_session_exercise_key unique (id, session_id, exercise_id);

-- 「その日のその種目の最後の塊」を引くため
create index session_exercises_session_exercise on session_exercises (session_id, exercise_id, item_order);

comment on column session_exercises.id is
  '塊の id。同じ種目を同じ日に2行並べると別の id になる（#406）';

-- 2. セットに塊への参照を足す
alter table workout_sets add column session_exercise_id uuid;

-- **updated_at は進めない。** 中身は変わっておらず、同期（ADR-0014）で全セットが
-- 降ってくるだけになる
update workout_sets s
set session_exercise_id = se.id
from session_exercises se
where se.session_id = s.session_id and se.exercise_id = s.exercise_id;

-- 塊が消えたら、セットは塊を持たない状態に戻す（session_id / exercise_id は残す）。
-- 生きているセットのある塊はアプリが消させない。ここで効くのは論理削除済みのセット
alter table workout_sets
  add constraint workout_sets_session_exercise_fkey
  foreign key (session_exercise_id, session_id, exercise_id)
  references session_exercises (id, session_id, exercise_id)
  on delete set null (session_exercise_id);

create index workout_sets_session_exercise_idx on workout_sets (session_exercise_id)
  where deleted_at is null;

comment on column workout_sets.session_exercise_id is
  'どの塊（その日の種目の行）のセットか。null は塊ができる前に記録したもので、種目の最初の塊として扱う（#406）';

-- RLS は既存のテーブルなので有効なまま（000020 / 000012）
