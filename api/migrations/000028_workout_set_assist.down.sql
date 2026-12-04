-- **補助（負の weight_kg）の行があると戻せない。** 0 以上の制約に違反して失敗する。
-- 黙って 0 に丸めると補助の事実が消え、挙上重量が体重ぶんまで膨らむので、
-- 失敗させて人に判断させる（戻すなら先に該当の行を直す）
alter table workout_sets drop constraint workout_sets_weight_kg_check;

alter table workout_sets add constraint workout_sets_weight_kg_check check (weight_kg >= 0);

comment on column workout_sets.weight_kg is
  'kg。bodyweight が立っているときは体重に足す追加分（加重）で、自重だけなら 0';
