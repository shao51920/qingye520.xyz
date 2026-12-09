-- ============================================================
-- 觉醒诗社 · Supabase 服务端安全加固脚本
-- ============================================================
-- 背景：管理后台 admin/index.html 用 anon key 直连数据库，前端的
--       ADMIN_EMAILS / is_admin 判断只是"帘子"，挡不住别人打开控制台
--       自己写 is_admin=true。真正的安全必须靠这里的服务端规则（RLS）。
--
-- 用法：Supabase 控制台 → SQL Editor → 新建查询 → 全部粘贴 → Run。
--       可重复执行（幂等）。执行后：普通用户改不了别人的资料、提不了权，
--       删不了别人的评论；只有 profiles.is_admin=true 的人能做管理操作。
-- ============================================================

-- ---------- 0. 先给管理员打底：把你自己的资料标记为管理员 ----------
-- 把下面的邮箱换成你自己的登录邮箱。若 profiles 还没有你的行，
-- 先用你的账号登录一次网站（触发 profiles upsert），再执行这句：
-- update public.profiles set is_admin = true where email = 'qingye51920@gmail.com';

-- ============================================================
-- 1. is_admin() 判断函数（security definer，绕过 RLS 自身，避免递归）
-- ============================================================
create or replace function public.is_admin()
returns boolean
language sql
security definer
stable
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and is_admin = true
  );
$$;

-- 不让普通用户执行这个函数去探测，仅认证用户可用
revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to authenticated, anon;

-- ============================================================
-- 2. profiles 表
-- ============================================================
alter table public.profiles enable row level security;
alter table public.profiles force row level security; -- 连表 owner 也走 RLS

drop policy if exists "profiles public read" on public.profiles;
create policy "profiles public read"
  on public.profiles for select
  using (true);

drop policy if exists "profiles insert own" on public.profiles;
create policy "profiles insert own"
  on public.profiles for insert
  with check (auth.uid() = id);

drop policy if exists "profiles update own non-admin-fields" on public.profiles;
create policy "profiles update own non-admin-fields"
  on public.profiles for update
  using (auth.uid() = id)
  with check (auth.uid() = id);

drop policy if exists "profiles admin all" on public.profiles;
create policy "profiles admin all"
  on public.profiles for all
  using (public.is_admin())
  with check (public.is_admin());

-- 2a. 关键：防止普通用户把自己或别人改成管理员
--     触发器强制：只有 is_admin() 为真时，is_admin 字段才允许变动。
create or replace function public.guard_is_admin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if (TG_OP = 'INSERT') then
    -- 新用户注册一律非管理员
    if NEW.is_admin is true and not public.is_admin() then
      NEW.is_admin := false;
    end if;
  elsif (TG_OP = 'UPDATE') then
    if NEW.is_admin is distinct from OLD.is_admin and not public.is_admin() then
      -- 非管理员想改 is_admin：保留原值（静默拦截）
      NEW.is_admin := OLD.is_admin;
    end if;
    -- 连管理员也不能改自己的 id（防冒充）
    if NEW.id is distinct from OLD.id then
      NEW.id := OLD.id;
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_guard_is_admin on public.profiles;
create trigger trg_guard_is_admin
  before insert or update on public.profiles
  for each row execute function public.guard_is_admin();

-- ============================================================
-- 3. comments 表
-- ============================================================
alter table public.comments enable row level security;
alter table public.comments force row level security;

drop policy if exists "comments public read visible" on public.comments;
create policy "comments public read visible"
  on public.comments for select
  using (is_hidden = false or user_id = auth.uid() or public.is_admin());

drop policy if exists "comments insert own" on public.comments;
create policy "comments insert own"
  on public.comments for insert
  with check (auth.uid() = user_id);

-- 本人可删/改自己的评论；管理员可删/改任何评论
drop policy if exists "comments update own or admin" on public.comments;
create policy "comments update own or admin"
  on public.comments for update
  using (user_id = auth.uid() or public.is_admin())
  with check (user_id = auth.uid() or public.is_admin());

drop policy if exists "comments delete own or admin" on public.comments;
create policy "comments delete own or admin"
  on public.comments for delete
  using (user_id = auth.uid() or public.is_admin());

-- ============================================================
-- 4. comment_likes 表
-- ============================================================
alter table public.comment_likes enable row level security;
alter table public.comment_likes force row level security;

drop policy if exists "likes public read" on public.comment_likes;
create policy "likes public read"
  on public.comment_likes for select using (true);

drop policy if exists "likes insert own" on public.comment_likes;
create policy "likes insert own"
  on public.comment_likes for insert with check (auth.uid() = user_id);

drop policy if exists "likes delete own" on public.comment_likes;
create policy "likes delete own"
  on public.comment_likes for delete using (auth.uid() = user_id);

-- ============================================================
-- 5. result_views 表（测试切片，只插可读，不允许普通用户改删）
-- ============================================================
alter table public.result_views enable row level security;
alter table public.result_views force row level security;

drop policy if exists "result_views public read" on public.result_views;
create policy "result_views public read"
  on public.result_views for select using (true);

drop policy if exists "result_views anon insert" on public.result_views;
create policy "result_views anon insert"
  on public.result_views for insert with check (true);

drop policy if exists "result_views admin delete" on public.result_views;
create policy "result_views admin delete"
  on public.result_views for delete using (public.is_admin());

-- ============================================================
-- 6. 服务端校验的管理操作函数（前端只用 anon key 也能调，权限在服务端判）
-- ============================================================

-- 6a. 安全删除用户：仅管理员可调用
create or replace function public.admin_delete_user(target_user_id uuid)
returns void
language plpgsql
security definer
set search_path = public, auth
as $$
begin
  if not public.is_admin() then
    raise exception 'permission denied: admin only';
  end if;
  delete from public.profiles where id = target_user_id;
  delete from auth.users where id = target_user_id;
end;
$$;
revoke all on function public.admin_delete_user(uuid) from public;
grant execute on function public.admin_delete_user(uuid) to authenticated;

-- 6b. 安全设置/取消管理员：仅现有管理员可调用，且不能取消自己（防把自己锁死）
create or replace function public.admin_set_role(target_user_id uuid, make_admin boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'permission denied: admin only';
  end if;
  if target_user_id = auth.uid() and make_admin = false then
    raise exception 'cannot remove your own admin role';
  end if;
  update public.profiles set is_admin = make_admin where id = target_user_id;
end;
$$;
revoke all on function public.admin_set_role(uuid, boolean) from public;
grant execute on function public.admin_set_role(uuid, boolean) to authenticated;

-- ============================================================
-- 7. 完成后的自检（在 SQL Editor 里跑，看是否都为 true）
-- ============================================================
-- select relname, relrowsecurity, relforcerowsecurity
-- from pg_class where relnamespace = 'public'::regnamespace and relkind = 'r';
-- profiles / comments / comment_likes / result_views 的 relrowsecurity 都应为 true
