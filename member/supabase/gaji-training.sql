-- Gaji: masa training (Glenn, 1 Dec 2026). Run after gaji-minimal.sql and presensi-otomatis.sql.
-- The same function changes are in attendance.sql. The data part at the end is for November 2026.
--   Training days (att_pay.training_start .. training_end) are ON in Rekap bulanan, not counted in
--   the gaji pokok (pro-rata on the month without them) and paid at att_pay.training_fee per day
--   (default 50.000). Profil staf > Gaji has the dates and the fee.

-- Masa training (Glenn, 1 Dec 2026): every day from training_start to training_end is ON in the
-- Rekap bulanan, but unpaid in the gaji (pro-rata on the month without those days) and paid at
-- training_fee per day instead.
alter table public.att_pay add column if not exists training_start date;
alter table public.att_pay add column if not exists training_end date;
alter table public.att_pay add column if not exists training_fee int not null default 50000 check (training_fee between 0 and 10000000);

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
        -- Masa training dates only (no fee), so the staff copy marks those days ON too.
        (select a.training_start from att_pay a where a.staff_id = p.id) as training_start,
        (select a.training_end from att_pay a where a.staff_id = p.id) as training_end,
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
      'training_start', a.training_start, 'training_end', a.training_end, 'training_fee', coalesce(a.training_fee, 50000),
      'join_date', a.join_date, 'job_title', a.job_title, 'updated_at', a.updated_at))
    from profiles p left join att_pay a on a.staff_id = p.id
    where p.role in ('staff', 'manager') and p.deleted_at is null), '[]');
end $$;

drop function if exists public.owner_set_pay(uuid, int, int, int, int, date, text);
drop function if exists public.owner_set_pay(uuid, int, int, int, int, date, text, int);
drop function if exists public.owner_set_pay(uuid, int, int, int, int, date, text, int, text, int);
-- p_training_start / p_training_end null with p_training_clear false keeps the saved training;
-- p_training_clear true removes it.
create or replace function public.owner_set_pay(p_staff uuid, p_base int, p_meal int, p_transport int, p_overtime_rate int,
  p_join date, p_title text, p_extra_day int default null, p_basis text default null, p_day_rate int default null,
  p_training_start date default null, p_training_end date default null, p_training_fee int default null,
  p_training_clear boolean default false) returns void
language plpgsql security definer set search_path = public
as $$
declare me uuid := public._require(array['owner'], 'Hanya pemilik.');
begin
  if not exists (select 1 from profiles where id = p_staff and role in ('staff', 'manager') and deleted_at is null) then
    raise exception 'Staf tidak ditemukan.';
  end if;
  if least(coalesce(p_base, 0), coalesce(p_meal, 0), coalesce(p_transport, 0), coalesce(p_overtime_rate, 0), coalesce(p_extra_day, 0), coalesce(p_day_rate, 0), coalesce(p_training_fee, 0)) < 0 then
    raise exception 'Angka tidak boleh minus.';
  end if;
  if p_basis is not null and p_basis not in ('bulanan', 'harian') then raise exception 'Jenis gaji tidak dikenal.'; end if;
  if (p_training_start is null) <> (p_training_end is null) then raise exception 'Isi tanggal mulai dan selesai training.'; end if;
  if p_training_end < p_training_start then raise exception 'Tanggal selesai training harus sesudah tanggal mulai.'; end if;
  if p_training_end - p_training_start > 90 then raise exception 'Masa training paling lama 90 hari.'; end if;
  -- A null p_extra_day, p_basis or p_day_rate (an older page) keeps what is saved.
  insert into att_pay (staff_id, base_salary, meal_per_day, transport, overtime_rate, extra_day_rate, pay_basis, day_rate, join_date, job_title, updated_at, updated_by,
    training_start, training_end, training_fee)
  values (p_staff, coalesce(p_base, 0), coalesce(p_meal, 0), coalesce(p_transport, 0), coalesce(p_overtime_rate, 0), coalesce(p_extra_day, 0),
          coalesce(p_basis, 'bulanan'), coalesce(p_day_rate, 0), p_join, nullif(trim(p_title), ''), now(), me, p_training_start, p_training_end, coalesce(p_training_fee, 50000))
  on conflict (staff_id) do update set base_salary = excluded.base_salary, meal_per_day = excluded.meal_per_day,
    transport = excluded.transport, overtime_rate = excluded.overtime_rate,
    extra_day_rate = coalesce(p_extra_day, att_pay.extra_day_rate), pay_basis = coalesce(p_basis, att_pay.pay_basis),
    day_rate = coalesce(p_day_rate, att_pay.day_rate), join_date = excluded.join_date,
    training_start = case when p_training_clear then null else coalesce(p_training_start, att_pay.training_start) end,
    training_end = case when p_training_clear then null else coalesce(p_training_end, att_pay.training_end) end,
    training_fee = coalesce(p_training_fee, att_pay.training_fee),
    job_title = excluded.job_title, updated_at = now(), updated_by = me;
  perform public._log('gaji_staf', jsonb_build_object('staff', p_staff));
end $$;

-- ---------------------------------------------------------------- data, November 2026 (Glenn, 1 Dec 2026)
-- Training: Fajar 1-7 Nov, Rany and Eoudia 31 Oct-6 Nov, 50.000 per day.
insert into public.att_pay (staff_id, training_start, training_end, training_fee, updated_at)
select p.id, v.s, v.e, 50000, now()
from public.profiles p join (values ('Fajar Prihantoro', date '2026-11-01', date '2026-11-07'),
  ('Rany Marlina', date '2026-10-31', date '2026-11-06'), ('Eoudia Samulla Vidiani', date '2026-10-31', date '2026-11-06')) v(n, s, e)
  on p.full_name = v.n
where p.deleted_at is null and p.role in ('staff', 'manager')
on conflict (staff_id) do update set training_start = excluded.training_start, training_end = excluded.training_end,
  training_fee = 50000, updated_at = now();

-- Lembur: Fajar 10.000 per jam.
update public.att_pay a set overtime_rate = 10000, updated_at = now()
from public.profiles p where p.id = a.staff_id and p.full_name = 'Fajar Prihantoro';

-- Kevin 23 Nov: libur. The correction scans that day are cancelled and the day becomes Libur.
-- (18 Nov stays Tidak hadir; 26 Nov, outside his schedule, stays ON.)
update public.att_events e set voided_at = now(), void_reason = 'Libur 23 Nov 2026 (Glenn, 1 Des 2026)'
from public.profiles p
where p.id = e.staff_id and p.full_name = 'Kevin Hadiyan' and e.voided_at is null
  and (e.at at time zone 'Asia/Jakarta')::date = date '2026-11-23';
delete from public.att_schedule s using public.profiles p
where p.id = s.staff_id and p.full_name = 'Kevin Hadiyan' and s.on_date = date '2026-11-23';
insert into public.att_schedule (staff_id, on_date, kind, note)
select p.id, date '2026-11-23', 'libur', 'Libur 23 Nov (Glenn, 1 Des 2026)'
from public.profiles p where p.full_name = 'Kevin Hadiyan' and p.deleted_at is null;
select public._log('data_gaji_nov_2026', jsonb_build_object('training', 3, 'lembur_fajar', 10000, 'kevin_libur', '2026-11-23'));

-- Check: one row each for Fajar, Rany, Eoudia (training), and Kevin's 23 Nov.
select p.full_name, a.training_start, a.training_end, a.training_fee, a.overtime_rate
from public.att_pay a join public.profiles p on p.id = a.staff_id order by p.full_name;
