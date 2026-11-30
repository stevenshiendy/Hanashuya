-- Presensi: pulang otomatis and rounding to the shift (Glenn, 30 Nov 2026). Run after attendance.sql
-- (and after gaji-minimal.sql if you run that too). The same changes are in attendance.sql.
--   Lupa scan pulang: at 23:59 the day closes at the shift's end time, marked pulang_otomatis.
--     An open break runs until then. The next day always starts with Masuk.
--   Rounding: Masuk early or up to att_late_minutes (10) late counts from the shift start; Pulang
--     from the end until att_overtime_after (60) minutes later counts to the end; a scanned break
--     up to its limit (+5) counts as the full break. So an on-time day is exactly the quota. Late in,
--     early out or a long break use the real time (less); staying 60+ minutes uses the real time (more).
--   Breaks are otherwise unchanged: no break scanned deducts nothing.

-- The last scan that counts (not voided, not older than att_stale_hours, the same day) before p_at.
create or replace function public._att_last(p_staff uuid, p_at timestamptz) returns att_events
language sql stable security definer set search_path = public
as $$
  select e.* from att_events e
  where e.staff_id = p_staff and e.voided_at is null and e.at <= p_at
    and e.at > p_at - make_interval(hours => (select att_stale_hours from settings where id = 1))
    -- Same day only (Glenn, 30 Nov 2026): a scan left open yesterday closed at 23:59 (pulang_otomatis).
    and public._local(e.at)::date = public._local(p_at)::date
  order by e.at desc, e.id desc limit 1
$$;

-- One person's day, one row per scheduled work block (kind 'jadwal'), plus a row for
-- any work outside the schedule ('di_luar_jadwal'), or one 'izin' row on approved leave.
-- Scans are grouped into sessions (Masuk to Pulang); each session goes to the block it
-- overlaps most (or the nearest block starting within 2 hours). p_now decides whether a
-- missing scan is already missing or simply has not happened yet.
-- flags: terlambat, tidak_hadir, tidak_scan_pulang, tidak_scan_kembali, istirahat_lebih,
--        pulang_awal, pulang_lewat (10 to 59 minutes after the end), lembur, di_luar_jadwal,
--        sedang_bekerja, sedang_istirahat, hadir_sebelum_pos (scheduled day before the POS start),
--        pulang_otomatis (no Pulang scan by 23:59: closed at the shift's end, see below).
-- Rounding to the shift (Glenn, 30 Nov 2026), for one session in a scheduled block: Masuk before
-- the start or within att_late_minutes after it counts from the start; Pulang from the end until
-- att_overtime_after minutes after it counts to the end; a scanned break up to its limit (+5)
-- counts as the full break. So an on-time day is exactly the quota. A late Masuk, an early Pulang
-- or a longer break use the real time (less than the quota); staying att_overtime_after or more
-- past the end uses the real time (more than the quota, and lembur). Breaks are not otherwise
-- changed: no break scanned deducts nothing. worked_min is the rounded time; masuk, break_min and
-- the late / early / overtime minutes stay the real ones.
create or replace function public._att_day(p_staff uuid, d date, p_now timestamptz)
returns table (work_date date, kind text, block_start time, block_end time, shift text, masuk timestamptz, pulang timestamptz,
  worked_min int, break_min int, break_limit int, late_min int, early_min int, overtime_min int, flags text[])
language plpgsql stable security definer set search_path = public
as $$
declare st settings := public._cfg(); r record; f text[];
  auto boolean; out_at timestamptz; cin timestamptz; cout timestamptz; cb int;
begin
  if public._att_on_leave(p_staff, d) then
    work_date := d; kind := 'izin'; worked_min := 0; break_min := 0; late_min := 0; early_min := 0; overtime_min := 0; flags := '{}';
    return next; return;
  end if;
  for r in
    with ev as (
      select e.action, e.at, e.id from att_events e
      where e.staff_id = p_staff and e.voided_at is null and (e.at at time zone st.tz)::date = d
    ),
    g as (select ev.*, sum((ev.action = 'masuk')::int) over (order by ev.at, ev.id) as grp from ev),
    l as (
      select g.*, lead(g.action) over w as la, lead(g.at) over w as lt,
        -- events after the session's first Pulang do not count
        sum((g.action = 'pulang')::int) over (partition by g.grp order by g.at, g.id rows between unbounded preceding and 1 preceding) as outs_before
      from g where g.grp > 0
      window w as (partition by g.grp order by g.at, g.id)
    ),
    ses as (
      select l.grp, min(l.at) filter (where l.action = 'masuk') as s_in,
        min(l.at) filter (where l.action = 'pulang') as s_out,
        coalesce(sum(extract(epoch from (l.lt - l.at)) / 60) filter (where l.action = 'istirahat' and l.la in ('kembali', 'pulang')), 0)::int as brk,
        bool_or(l.action = 'istirahat' and l.la is null) as on_break,
        max(l.at) filter (where l.action = 'istirahat' and l.la is null) as brk_open,
        bool_or(l.action = 'istirahat' and l.la = 'pulang') as no_back
      from l where coalesce(l.outs_before, 0) = 0 group by l.grp
    ),
    b as (
      select row_number() over (order by x.start_time) as bi, x.start_time, x.end_time, x.shift, x.break_minutes,
        (d + x.start_time) at time zone st.tz as bs, (d + x.end_time) at time zone st.tz as be
      from public._att_blocks(p_staff, d) x where x.kind = 'kerja'
    ),
    m as (
      select ses.*, (
        select b.bi from b
        where least(coalesce(ses.s_out, greatest(b.be, ses.s_in)), b.be) > greatest(ses.s_in, b.bs)
           or abs(extract(epoch from (ses.s_in - b.bs))) <= 7200
        order by greatest(0, extract(epoch from (least(coalesce(ses.s_out, greatest(b.be, ses.s_in)), b.be) - greatest(ses.s_in, b.bs)))) desc,
                 abs(extract(epoch from (ses.s_in - b.bs)))
        limit 1) as bi
      from ses
    )
    select b.bi, b.start_time, b.end_time, b.shift, b.break_minutes, b.bs, b.be,
      min(m.s_in) as s_in, (array_agg(m.s_out order by m.s_in desc))[1] as s_out,
      count(m.grp) as n, bool_or(m.s_out is null and not m.on_break) as open_work,
      bool_or(m.on_break) as on_break, bool_or(m.no_back) as no_back, coalesce(sum(m.brk), 0)::int as brk,
      coalesce(sum(extract(epoch from (m.s_out - m.s_in)) / 60 - m.brk) filter (where m.s_out is not null), 0)::int as worked,
      max(m.brk_open) as brk_open
    from b left join m on m.bi = b.bi
    group by b.bi, b.start_time, b.end_time, b.shift, b.break_minutes, b.bs, b.be
    union all
    select null, null, null, null, 60, null, null, m.s_in, m.s_out, 1, m.s_out is null and not m.on_break, m.on_break, m.no_back, m.brk,
      coalesce((extract(epoch from (m.s_out - m.s_in)) / 60 - m.brk)::int, 0), m.brk_open
    from m where m.bi is null
    order by 8 nulls last
  loop
    f := '{}';
    work_date := d; block_start := r.start_time; block_end := r.end_time; shift := r.shift;
    masuk := r.s_in; pulang := r.s_out; worked_min := greatest(r.worked, 0); break_min := r.brk; break_limit := r.break_minutes;
    late_min := 0; early_min := 0; overtime_min := 0;
    kind := case when r.bi is null then 'di_luar_jadwal' else 'jadwal' end;
    if r.bi is null then f := f || 'di_luar_jadwal'::text; end if;
    if r.n = 0 and r.bi is not null and d < public._att_pos_start() then
      -- Before the POS and QR presensi started (Glenn, 19 Nov 2026): no scans exist, so a
      -- scheduled block counts as worked to the schedule (break taken in full), shown green.
      masuk := r.bs; pulang := r.be; break_min := r.break_minutes;
      worked_min := greatest(floor(extract(epoch from (r.be - r.bs)) / 60)::int - r.break_minutes, 0);
      f := f || 'hadir_sebelum_pos'::text;
    elsif r.n = 0 then
      if p_now > r.be then f := f || 'tidak_hadir'::text; end if;
    else
      if r.bs is not null and r.s_in > r.bs + make_interval(mins => st.att_late_minutes) then
        late_min := floor(extract(epoch from (r.s_in - r.bs)) / 60)::int; f := f || 'terlambat'::text;
      end if;
      -- Pulang otomatis (Glenn, 30 Nov 2026): a scheduled session still open when the day is over
      -- (after 23:59) closes at the shift's end, and an open break runs until then.
      auto := r.bi is not null and r.n = 1 and (r.open_work or r.on_break) and d < public._local(p_now)::date;
      if auto then
        out_at := greatest(r.be, r.s_in);
        pulang := out_at;
        if r.on_break and r.brk_open is not null then
          break_min := r.brk + greatest(floor(extract(epoch from (out_at - r.brk_open)) / 60)::int, 0);
        end if;
        f := f || 'pulang_otomatis'::text;
      elsif r.on_break then
        f := f || case when p_now - r.s_in > make_interval(hours => st.att_stale_hours) or d < public._local(p_now)::date
                    then 'tidak_scan_kembali' else 'sedang_istirahat' end;
      elsif r.open_work then
        f := f || case when p_now - r.s_in > make_interval(hours => st.att_stale_hours) or d < public._local(p_now)::date
                         or (r.be is not null and p_now > r.be + interval '3 hours')
                    then 'tidak_scan_pulang' else 'sedang_bekerja' end;
      end if;
      if r.no_back then f := f || 'tidak_scan_kembali'::text; end if;
      -- Break QR (Glenn, 12 Nov 2026): 1 hour, late only after 5 minutes over.
      if break_min > r.break_minutes + 5 then f := f || 'istirahat_lebih'::text; end if;
      if r.be is not null and r.s_out is not null and not r.open_work and not r.on_break then
        if r.s_out < r.be then
          early_min := floor(extract(epoch from (r.be - r.s_out)) / 60)::int;
          if early_min > 0 then f := f || 'pulang_awal'::text; end if;
        elsif r.s_out >= r.be + make_interval(mins => st.att_overtime_after) then
          overtime_min := floor(extract(epoch from (r.s_out - r.be)) / 60)::int; f := f || 'lembur'::text;
        elsif r.s_out > r.be + make_interval(mins => st.att_out_minutes) then
          f := f || 'pulang_lewat'::text;
        end if;
      end if;
      -- Rounding to the shift (see the note above the function).
      if r.bi is not null and r.n = 1 and pulang is not null then
        cin := case when r.s_in <= r.bs + make_interval(mins => st.att_late_minutes) then r.bs else r.s_in end;
        cout := case when pulang >= r.be and pulang < r.be + make_interval(mins => st.att_overtime_after) then r.be else pulang end;
        cb := case when break_min > 0 and break_min <= r.break_minutes + 5 then r.break_minutes else break_min end;
        worked_min := greatest(floor(extract(epoch from (cout - cin)) / 60)::int - cb, 0);
      end if;
    end if;
    flags := f;
    return next;
  end loop;
end $$;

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
