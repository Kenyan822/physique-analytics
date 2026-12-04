-- 塊（#406）をやめ、1日1種目1行に戻す。
--
-- **同じ日に同じ種目の行が複数ある場合は、item_order が最小の1行だけ残して他を消す。**
-- 旧主キー (session_id, exercise_id) を張れないため。消える行に属していたセットは
-- 消さない（セットは塊の列ごと失うだけで、session_id / exercise_id で同じ種目に残る）。
-- 失うのは「どの塊だったか」と、消えた行の並び順だけ。item_order は飛び番になりうるが、
-- クライアントは item_order で並べるだけなので順序は保たれる。

alter table workout_sets drop constraint workout_sets_session_exercise_fkey;
drop index if exists workout_sets_session_exercise_idx;
alter table workout_sets drop column session_exercise_id;

delete from session_exercises a
using session_exercises b
where a.session_id = b.session_id
  and a.exercise_id = b.exercise_id
  and (a.item_order, a.id) > (b.item_order, b.id);

drop index if exists session_exercises_session_exercise;
alter table session_exercises drop constraint session_exercises_id_session_exercise_key;
alter table session_exercises drop constraint session_exercises_pkey;
alter table session_exercises drop column id;
alter table session_exercises add primary key (session_id, exercise_id);
