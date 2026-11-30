-- Gaji: minimal masuk, hari lebih and gaji harian (Glenn, 30 Nov 2026). Run after attendance.sql.
-- The same changes are in attendance.sql, so re-running that file also covers this one.
-- Rules (used by the Gaji sheet of Rekap bulanan, js/att-gaji-xlsx.js):
--   bulanan (fulltime):
--     jatah OFF     = 1 per full week of the period (29-31 days: 4)
--     minimal masuk = days in the period - jatah OFF
--     gaji pokok    = gaji pokok x MIN(days ON, minimal) / minimal  (pro-rata below the minimum)
--     hari lebih    = days ON above the minimum, paid at att_pay.extra_day_rate
--   harian (part-time, Kevin): att_pay.day_rate x days ON + approved lembur; no minimum, no hari lebih

-- Hari lebih (Glenn, 30 Nov 2026): each day ON above the month's minimum (days in the period
-- minus one OFF per week) is paid at this rate. Gaji pokok is pro-rata below the minimum.
alter table public.att_pay add column if not exists extra_day_rate int not null default 0 check (extra_day_rate between 0 and 10000000);
-- Jenis gaji (Glenn, 30 Nov 2026: Kevin is part-time): 'bulanan' follows the minimal masuk rule above;
-- 'harian' is paid day_rate x days ON plus approved lembur, with no minimum and no jatah OFF.
alter table public.att_pay add column if not exists pay_basis text not null default 'bulanan' check (pay_basis in ('bulanan', 'harian'));
alter table public.att_pay add column if not exists day_rate int not null default 0 check (day_rate between 0 and 10000000);

-- Recap for any period (Glenn, 11 Nov: monthly, weekly or custom), optionally one staff member.
-- m0 / m1 are the first and last day, both inclusive.
create or replace function public.att_recap_range(p_from date, p_to date, p_staff uuid default null) returns json
language plpgsql stable security definer set search_path = public
as $$
declare me uuid := public._require(array['manager', 'owner'], 'Hanya pemilik atau manajer.');
  m0 date := p_from; m1 date := p_to;
begin
  if m0 is null or m1 is null then raise exception 'Pilih tanggal awal dan akhir.'; end if;
  if m1 < m0 then raise exception 'Tanggal akhir harus sesudah tanggal awal.'; end if;
  if m1 - m0 > 366 then raise exception 'Rentang paling lama 1 tahun.'; end if;
  return (
  with dd as (
    select sp.id as sid, x.* from profiles sp
    cross join generate_series(m0, m1, interval '1 day') g
    cross join lateral public._att_day(sp.id, g::date, now()) x
    where sp.role in ('staff', 'manager') and sp.deleted_at is null and (p_staff is null or sp.id = p_staff)
  )
  select json_build_object('month', to_char(m0, 'YYYY-MM'), 'from', m0, 'to', m1, 'days_in_range', m1 - m0 + 1, 'people', coalesce((
    select json_agg(x order by x.full_name) from (
      select p.id, public._first_name(p.full_name) as name, p.full_name, p.whatsapp, p.role,
        -- Jenis gaji only (no amounts), so the staff copy of the export can fill OFF LEMBUR right.
        coalesce((select a.pay_basis from att_pay a where a.staff_id = p.id), 'bulanan') as pay_basis,
        b.bank_name, b.bank_account, b.bank_holder,
        (select count(distinct d.work_date) from dd d where d.sid = p.id and d.masuk is not null) as days_worked,
        (select coalesce(sum(d.worked_min), 0) from dd d where d.sid = p.id) as worked_min,
        -- Daily working-time target (Glenn, 12 Nov 2026): 9 hours unless set per person (Kevin 5).
        coalesce(p.work_target_min, 540) as work_target_min,
        (select count(distinct d.work_date) from dd d where d.sid = p.id and d.masuk is not null) * coalesce(p.work_target_min, 540) as target_total_min,
        (select coalesce(sum(greatest(coalesce(p.work_target_min, 540) - t.w, 0)), 0) from (
            select sum(d.worked_min) as w from dd d where d.sid = p.id and d.masuk is not null group by d.work_date) t) as short_min,
        (select count(*) from dd d where d.sid = p.id and 'terlambat' = any (d.flags)) as late_count,
        (select coalesce(sum(d.late_min), 0) from dd d where d.sid = p.id) as late_min,
        (select coalesce(sum(d.break_min), 0) from dd d where d.sid = p.id) as break_min,
        (select count(*) from dd d where d.sid = p.id and 'istirahat_lebih' = any (d.flags)) as break_over_count,
        (select coalesce(sum(d.early_min), 0) from dd d where d.sid = p.id) as early_min,
        (select coalesce(sum(d.overtime_min), 0) from dd d where d.sid = p.id) as overtime_candidate_min,
        (select coalesce(sum(o.minutes), 0) from att_overtime o where o.staff_id = p.id and o.status = 'disetujui' and o.work_date between m0 and m1) as overtime_approved_min,
        (select count(*) from generate_series(m0, m1, interval '1 day') g where public._att_on_leave(p.id, g::date)) as leave_days,
        (select count(*) from dd d where d.sid = p.id and 'tidak_hadir' = any (d.flags)) as absent_count,
        (select count(*) from dd d where d.sid = p.id and (d.flags && array['tidak_scan_pulang', 'tidak_scan_kembali', 'pulang_otomatis'])) as missing_scans,
        (select coalesce(json_agg(json_build_object('date', d.work_date, 'kind', d.kind, 'start', to_char(d.block_start, 'HH24:MI'),
            'end', to_char(d.block_end, 'HH24:MI'), 'shift', d.shift, 'masuk', d.masuk, 'pulang', d.pulang, 'worked_min', d.worked_min,
            'break_min', d.break_min, 'late_min', d.late_min, 'early_min', d.early_min, 'overtime_min', d.overtime_min, 'flags', d.flags)
            order by d.work_date, d.block_start nulls last), '[]') from dd d where d.sid = p.id) as days,
        (select coalesce(json_agg(json_build_object('id', l.id, 'start', l.start_date, 'end', l.end_date, 'reason', l.reason,
            'status', l.status, 'note', l.decision_note, 'created_at', l.created_at) order by l.start_date), '[]')
          from att_leave l where l.staff_id = p.id and l.start_date <= m1 and l.end_date >= m0) as leaves
      from profiles p left join att_profiles b on b.staff_id = p.id
      where p.role in ('staff', 'manager') and p.deleted_at is null and (p_staff is null or p.id = p_staff)
    ) x), '[]')));
end $$;

create or replace function public.owner_pay_list() returns json
language plpgsql stable security definer set search_path = public
as $$
declare me uuid := public._require(array['owner'], 'Hanya pemilik.');
begin
  return coalesce((select json_agg(json_build_object('staff_id', p.id, 'base_salary', coalesce(a.base_salary, 0),
      'meal_per_day', coalesce(a.meal_per_day, 0), 'transport', coalesce(a.transport, 0), 'overtime_rate', coalesce(a.overtime_rate, 0),
      'extra_day_rate', coalesce(a.extra_day_rate, 0), 'pay_basis', coalesce(a.pay_basis, 'bulanan'), 'day_rate', coalesce(a.day_rate, 0),
      'join_date', a.join_date, 'job_title', a.job_title, 'updated_at', a.updated_at))
    from profiles p left join att_pay a on a.staff_id = p.id
    where p.role in ('staff', 'manager') and p.deleted_at is null), '[]');
end $$;

drop function if exists public.owner_set_pay(uuid, int, int, int, int, date, text);
drop function if exists public.owner_set_pay(uuid, int, int, int, int, date, text, int);
create or replace function public.owner_set_pay(p_staff uuid, p_base int, p_meal int, p_transport int, p_overtime_rate int,
  p_join date, p_title text, p_extra_day int default null, p_basis text default null, p_day_rate int default null) returns void
language plpgsql security definer set search_path = public
as $$
declare me uuid := public._require(array['owner'], 'Hanya pemilik.');
begin
  if not exists (select 1 from profiles where id = p_staff and role in ('staff', 'manager') and deleted_at is null) then
    raise exception 'Staf tidak ditemukan.';
  end if;
  if least(coalesce(p_base, 0), coalesce(p_meal, 0), coalesce(p_transport, 0), coalesce(p_overtime_rate, 0), coalesce(p_extra_day, 0), coalesce(p_day_rate, 0)) < 0 then
    raise exception 'Angka tidak boleh minus.';
  end if;
  if p_basis is not null and p_basis not in ('bulanan', 'harian') then raise exception 'Jenis gaji tidak dikenal.'; end if;
  -- A null p_extra_day, p_basis or p_day_rate (an older page) keeps what is saved.
  insert into att_pay (staff_id, base_salary, meal_per_day, transport, overtime_rate, extra_day_rate, pay_basis, day_rate, join_date, job_title, updated_at, updated_by)
  values (p_staff, coalesce(p_base, 0), coalesce(p_meal, 0), coalesce(p_transport, 0), coalesce(p_overtime_rate, 0), coalesce(p_extra_day, 0),
          coalesce(p_basis, 'bulanan'), coalesce(p_day_rate, 0), p_join, nullif(trim(p_title), ''), now(), me)
  on conflict (staff_id) do update set base_salary = excluded.base_salary, meal_per_day = excluded.meal_per_day,
    transport = excluded.transport, overtime_rate = excluded.overtime_rate,
    extra_day_rate = coalesce(p_extra_day, att_pay.extra_day_rate), pay_basis = coalesce(p_basis, att_pay.pay_basis),
    day_rate = coalesce(p_day_rate, att_pay.day_rate), join_date = excluded.join_date,
    job_title = excluded.job_title, updated_at = now(), updated_by = me;
  perform public._log('gaji_staf', jsonb_build_object('staff', p_staff));
end $$;
