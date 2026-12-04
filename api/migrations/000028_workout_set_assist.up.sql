-- 自重の種目で補助（アシスト）の重さを記録できるようにする（#405）。
--
-- アシストマシンの懸垂・ディップスは、実際の負荷が「体重 − 補助」になる。
-- 000025 で weight_kg を「体重に足す加重」にしたので、**補助は負の加重で表す**
-- （補助 20kg = -20）。挙上重量は今までどおり「その日の体重 + weight_kg」。
--
-- **負を許すのは自重のときだけ。** 自重でない種目の負の重さは打ち間違いでしかない。
-- 体重を上回る補助は弾かない（その日の体重は別テーブルにあり、CHECK では見られない）。
-- -200 未満は打ち間違いとして弾く。
--
-- 古い制約の名前は pg_constraint で確かめた（000001 の列制約で自動の名前）
alter table workout_sets drop constraint workout_sets_weight_kg_check;

alter table workout_sets add constraint workout_sets_weight_kg_check check (
  case when bodyweight then weight_kg >= -200 else weight_kg >= 0 end
);

comment on column workout_sets.weight_kg is
  'kg。bodyweight が立っているときは体重に足す差分で、加重は正・補助は負・自重だけなら 0（#335 / #405）';
