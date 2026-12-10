-- SHAKE YOGA（Vincent 老師專用）完整 Supabase 建置腳本（正式連線版）
-- 建議在 SQL Editor 中分段貼上執行

-- ==========================================
-- 1. 建立資料表
-- ==========================================
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '學員',
  role text not null default 'member' check (role in ('member', 'admin')),
  credits integer not null default 0 check (credits >= 0),
  credits_expires_at timestamptz,
  created_at timestamptz not null default now()
);

alter table public.profiles add column if not exists full_name text not null default '學員';
alter table public.profiles add column if not exists role text not null default 'member';
alter table public.profiles add column if not exists credits integer not null default 0;
alter table public.profiles add column if not exists credits_expires_at timestamptz;

create table if not exists public.classes (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  category text not null check (category in ('hatha', 'vinyasa', 'yin')),
  instructor_name text not null default 'Vincent 老師',
  room text not null default 'SHAKE YOGA 靜心木質廳',
  starts_at timestamptz not null,
  duration_minutes integer not null default 60,
  capacity integer not null default 18 check (capacity between 1 and 18),
  booked_count integer not null default 0 check (booked_count >= 0 and booked_count <= capacity),
  credits_cost integer not null default 1 check (credits_cost = 1),
  created_at timestamptz not null default now()
);

create table if not exists public.bookings (
  id uuid primary key default gen_random_uuid(),
  class_id uuid not null references public.classes(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  status text not null check (status in ('booked', 'waitlist', 'cancelled')),
  checked_in boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists uniq_active_booking
  on public.bookings(class_id, user_id)
  where status in ('booked', 'waitlist');

create table if not exists public.transfer_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  amount_ntd integer not null default 2000,
  points integer not null default 8,
  last5_digits char(5) not null,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  reviewed_by uuid references public.profiles(id),
  created_at timestamptz not null default now(),
  reviewed_at timestamptz
);

create table if not exists public.credit_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  delta integer not null,
  balance_after integer not null,
  reason text not null,
  created_at timestamptz not null default now()
);

-- ==========================================
-- 2. 新註冊學員自動建立 Profile Trigger
-- ==========================================
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
as $$
begin
  insert into public.profiles (id, full_name, role, credits)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'full_name', split_part(new.email, '@', 1), '學員'),
    'member',
    0
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

-- ==========================================
-- 3. RLS 權限設定
-- ==========================================
alter table public.profiles enable row level security;
alter table public.classes enable row level security;
alter table public.bookings enable row level security;
alter table public.transfer_requests enable row level security;
alter table public.credit_logs enable row level security;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin'
  );
$$;

drop policy if exists "profiles_select_own_or_admin" on public.profiles;
create policy "profiles_select_own_or_admin" on public.profiles
  for select using (auth.uid() = id or public.is_admin());

drop policy if exists "profiles_insert_own" on public.profiles;
create policy "profiles_insert_own" on public.profiles
  for insert with check (auth.uid() = id);

drop policy if exists "classes_select_authenticated" on public.classes;
create policy "classes_select_authenticated" on public.classes
  for select using (auth.role() = 'authenticated');

drop policy if exists "classes_admin_all" on public.classes;
create policy "classes_admin_all" on public.classes
  for all using (public.is_admin());

drop policy if exists "bookings_select_own_or_admin" on public.bookings;
create policy "bookings_select_own_or_admin" on public.bookings
  for select using (auth.uid() = user_id or public.is_admin());

drop policy if exists "bookings_admin_all" on public.bookings;
create policy "bookings_admin_all" on public.bookings
  for all using (public.is_admin());

drop policy if exists "transfers_select_own_or_admin" on public.transfer_requests;
create policy "transfers_select_own_or_admin" on public.transfer_requests
  for select using (auth.uid() = user_id or public.is_admin());

drop policy if exists "transfers_insert_own" on public.transfer_requests;
create policy "transfers_insert_own" on public.transfer_requests
  for insert with check (auth.uid() = user_id);

drop policy if exists "transfers_admin_update" on public.transfer_requests;
create policy "transfers_admin_update" on public.transfer_requests
  for update using (public.is_admin());

drop policy if exists "logs_select_own_or_admin" on public.credit_logs;
create policy "logs_select_own_or_admin" on public.credit_logs
  for select using (auth.uid() = user_id or public.is_admin());

-- ==========================================
-- 4. 核心交易函式（RPC）
-- ==========================================
create or replace function public.book_class(p_class_id uuid)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_user_id uuid := auth.uid();
  v_profile public.profiles%rowtype;
  v_class public.classes%rowtype;
  v_status text;
begin
  if v_user_id is null then raise exception '請先登入'; end if;

  select * into v_class from public.classes where id = p_class_id for update;
  if not found then raise exception '找不到該課程'; end if;
  if v_class.starts_at <= now() then raise exception '課程已開始，無法預約'; end if;

  select * into v_profile from public.profiles where id = v_user_id for update;

  if exists (
    select 1 from public.bookings
    where class_id = p_class_id and user_id = v_user_id and status in ('booked', 'waitlist')
  ) then
    raise exception '您已預約或正在候補此課程';
  end if;

  if v_class.booked_count < v_class.capacity then
    if v_profile.credits < 1 or v_profile.credits_expires_at is null or v_profile.credits_expires_at < now() then
      raise exception '點數不足或已超過三個月使用期限';
    end if;

    update public.profiles set credits = credits - 1 where id = v_user_id;
    update public.classes set booked_count = booked_count + 1 where id = p_class_id;
    insert into public.bookings(class_id, user_id, status) values (p_class_id, v_user_id, 'booked');
    insert into public.credit_logs(user_id, delta, balance_after, reason)
    values (v_user_id, -1, v_profile.credits - 1, '預約「' || v_class.title || '」');
    v_status := 'booked';
  else
    insert into public.bookings(class_id, user_id, status) values (p_class_id, v_user_id, 'waitlist');
    v_status := 'waitlist';
  end if;

  return jsonb_build_object('status', v_status);
end;
$$;

create or replace function public.cancel_booking(p_booking_id uuid)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_user_id uuid := auth.uid();
  v_booking public.bookings%rowtype;
  v_class public.classes%rowtype;
  v_profile public.profiles%rowtype;
  v_waitlist public.bookings%rowtype;
  v_wait_profile public.profiles%rowtype;
  v_promoted_user uuid := null;
begin
  select * into v_booking from public.bookings where id = p_booking_id and user_id = v_user_id for update;
  if not found then raise exception '找不到預約紀錄'; end if;

  select * into v_class from public.classes where id = v_booking.class_id for update;

  if v_booking.status = 'waitlist' then
    update public.bookings set status = 'cancelled', updated_at = now() where id = p_booking_id;
    return jsonb_build_object('result', 'waitlist_cancelled');
  end if;

  if v_booking.status <> 'booked' then raise exception '此預約狀態無法取消'; end if;
  if v_class.starts_at - now() < interval '3 hours' then
    raise exception '距離開課已不足 3 小時，依規定無法取消與退點';
  end if;

  update public.bookings set status = 'cancelled', updated_at = now() where id = p_booking_id;
  select * into v_profile from public.profiles where id = v_user_id for update;
  update public.profiles set credits = credits + 1 where id = v_user_id;
  insert into public.credit_logs(user_id, delta, balance_after, reason)
  values (v_user_id, 1, v_profile.credits + 1, '取消「' || v_class.title || '」退還 1 點');

  for v_waitlist in
    select * from public.bookings
    where class_id = v_class.id and status = 'waitlist'
    order by created_at asc
    for update
  loop
    select * into v_wait_profile from public.profiles where id = v_waitlist.user_id for update;
    if v_wait_profile.credits >= 1 and v_wait_profile.credits_expires_at is not null and v_wait_profile.credits_expires_at > now() then
      update public.bookings set status = 'booked', updated_at = now() where id = v_waitlist.id;
      update public.profiles set credits = credits - 1 where id = v_waitlist.user_id;
      insert into public.credit_logs(user_id, delta, balance_after, reason)
      values (v_waitlist.user_id, -1, v_wait_profile.credits - 1, '候補遞補成功「' || v_class.title || '」');
      v_promoted_user := v_waitlist.user_id;
      exit;
    end if;
  end loop;

  if v_promoted_user is null then
    update public.classes set booked_count = greatest(0, booked_count - 1) where id = v_class.id;
  end if;

  return jsonb_build_object('result', 'cancelled', 'promoted_user_id', v_promoted_user);
end;
$$;

create or replace function public.approve_transfer(p_request_id uuid)
returns void
language plpgsql
security definer
as $$
declare
  v_admin public.profiles%rowtype;
  v_req public.transfer_requests%rowtype;
  v_member public.profiles%rowtype;
  v_new_expiry timestamptz := now() + interval '3 months';
begin
  select * into v_admin from public.profiles where id = auth.uid();
  if v_admin.role <> 'admin' then raise exception '僅 Vincent 老師可審核匯款'; end if;

  select * into v_req from public.transfer_requests where id = p_request_id for update;
  if not found or v_req.status <> 'pending' then raise exception '該筆申請不存在或已處理'; end if;

  select * into v_member from public.profiles where id = v_req.user_id for update;
  update public.transfer_requests set status = 'approved', reviewed_by = v_admin.id, reviewed_at = now() where id = p_request_id;
  update public.profiles
    set credits = credits + v_req.points,
        credits_expires_at = greatest(coalesce(credits_expires_at, now()), v_new_expiry)
    where id = v_req.user_id;
  insert into public.credit_logs(user_id, delta, balance_after, reason)
  values (v_req.user_id, v_req.points, v_member.credits + v_req.points,
          '匯款對帳完成（末五碼 ' || v_req.last5_digits || '）核發 8 堂套票');
end;
$$;

create or replace function public.admin_adjust_credits(
  p_user_id uuid,
  p_delta integer,
  p_reason text default 'Vincent 老師手動調整'
)
returns void
language plpgsql
security definer
as $$
declare
  v_admin public.profiles%rowtype;
  v_member public.profiles%rowtype;
  v_next integer;
  v_new_expiry timestamptz := now() + interval '3 months';
begin
  select * into v_admin from public.profiles where id = auth.uid();
  if v_admin.role <> 'admin' then raise exception '僅 Vincent 老師可調整點數'; end if;

  select * into v_member from public.profiles where id = p_user_id for update;
  if not found then raise exception '找不到該學員'; end if;

  v_next := greatest(0, v_member.credits + p_delta);
  update public.profiles
    set credits = v_next,
        credits_expires_at = case
          when p_delta > 0 then greatest(coalesce(credits_expires_at, now()), v_new_expiry)
          else credits_expires_at
        end
    where id = p_user_id;

  insert into public.credit_logs(user_id, delta, balance_after, reason)
  values (p_user_id, p_delta, v_next, p_reason);
end;
$$;

create or replace function public.admin_delete_class(p_class_id uuid)
returns void
language plpgsql
security definer
as $$
declare
  v_admin public.profiles%rowtype;
  v_class public.classes%rowtype;
  v_b public.bookings%rowtype;
  v_member public.profiles%rowtype;
begin
  select * into v_admin from public.profiles where id = auth.uid();
  if v_admin.role <> 'admin' then raise exception '僅 Vincent 老師可刪除課程'; end if;

  select * into v_class from public.classes where id = p_class_id for update;
  if not found then raise exception '找不到該課程'; end if;

  for v_b in
    select * from public.bookings
    where class_id = p_class_id and status = 'booked'
    for update
  loop
    select * into v_member from public.profiles where id = v_b.user_id for update;
    update public.profiles set credits = credits + 1 where id = v_b.user_id;
    insert into public.credit_logs(user_id, delta, balance_after, reason)
    values (v_b.user_id, 1, v_member.credits + 1, '課程停開刪除「' || v_class.title || '」退還 1 點');
  end loop;

  delete from public.classes where id = p_class_id;
end;
$$;

create or replace function public.admin_add_booking(
  p_class_id uuid,
  p_user_id uuid,
  p_deduct_credit boolean default true
)
returns void
language plpgsql
security definer
as $$
declare
  v_admin public.profiles%rowtype;
  v_class public.classes%rowtype;
  v_member public.profiles%rowtype;
begin
  select * into v_admin from public.profiles where id = auth.uid();
  if v_admin.role <> 'admin' then raise exception '僅 Vincent 老師可手動新增學員'; end if;

  select * into v_class from public.classes where id = p_class_id for update;
  if not found then raise exception '找不到該課程'; end if;
  if v_class.booked_count >= v_class.capacity then
    raise exception '已達本堂人數上限（% 人），無法再新增學員', v_class.capacity;
  end if;

  if exists (
    select 1 from public.bookings
    where class_id = p_class_id and user_id = p_user_id and status in ('booked', 'waitlist')
  ) then
    raise exception '該學員已在名單或候補中';
  end if;

  if p_deduct_credit then
    select * into v_member from public.profiles where id = p_user_id for update;
    if v_member.credits < 1 then raise exception '該學員點數不足 1 點'; end if;
    update public.profiles set credits = credits - 1 where id = p_user_id;
    insert into public.credit_logs(user_id, delta, balance_after, reason)
    values (p_user_id, -1, v_member.credits - 1, '教練手動報名「' || v_class.title || '」');
  end if;

  update public.classes set booked_count = booked_count + 1 where id = p_class_id;
  insert into public.bookings(class_id, user_id, status) values (p_class_id, p_user_id, 'booked');
end;
$$;

create or replace function public.admin_remove_booking(
  p_booking_id uuid,
  p_refund_credit boolean default true
)
returns void
language plpgsql
security definer
as $$
declare
  v_admin public.profiles%rowtype;
  v_booking public.bookings%rowtype;
  v_class public.classes%rowtype;
  v_member public.profiles%rowtype;
begin
  select * into v_admin from public.profiles where id = auth.uid();
  if v_admin.role <> 'admin' then raise exception '僅 Vincent 老師可移除學員'; end if;

  select * into v_booking from public.bookings where id = p_booking_id for update;
  if not found or v_booking.status <> 'booked' then raise exception '找不到有效的報名紀錄'; end if;

  select * into v_class from public.classes where id = v_booking.class_id for update;
  update public.bookings set status = 'cancelled', updated_at = now() where id = p_booking_id;
  update public.classes set booked_count = greatest(0, booked_count - 1) where id = v_class.id;

  if p_refund_credit then
    select * into v_member from public.profiles where id = v_booking.user_id for update;
    update public.profiles set credits = credits + 1 where id = v_booking.user_id;
    insert into public.credit_logs(user_id, delta, balance_after, reason)
    values (v_booking.user_id, 1, v_member.credits + 1, '教練從名單移除「' || v_class.title || '」退還 1 點');
  end if;
end;
$$;

-- ==========================================
-- 5. 每日點數三個月效期自動歸零排程
-- ==========================================
create extension if not exists pg_cron;

select cron.schedule(
  'expire-shake-yoga-credits-daily',
  '5 0 * * *',
  $$
    with expired as (
      update public.profiles
      set credits = 0
      where credits > 0 and credits_expires_at < now()
      returning id, credits
    )
    insert into public.credit_logs(user_id, delta, balance_after, reason)
    select id, 0, 0, '三個月效期屆滿點數自動歸零' from expired;
  $$
);
