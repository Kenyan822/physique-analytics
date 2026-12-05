-- 空のテーブルを作り直す（000018 と同じ形）。**消えた行は戻らない**
create table routines (
  id         uuid        primary key default gen_random_uuid(),
  name       text        not null check (length(name) between 1 and 100),
  is_active  boolean     not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

create unique index routines_one_active
  on routines ((true)) where is_active and deleted_at is null;

create table routine_days (
  routine_id  uuid    not null references routines (id) on delete cascade,
  day_order   integer not null check (day_order >= 1),
  template_id uuid    not null references templates (id),

  primary key (routine_id, day_order),
  constraint routine_days_template_unique unique (routine_id, template_id)
);

alter table routines enable row level security;
alter table routine_days enable row level security;
