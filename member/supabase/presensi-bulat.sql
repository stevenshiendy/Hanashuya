-- Presensi: early arrivals and rounding (audit, 1 Dec 2026). Run after presensi-otomatis.sql.
-- The same change is in attendance.sql. Masuk rounds to the shift start only when it is up to
-- 60 minutes early (or up to 10 late); someone in hours early is working another shift, so the
-- real time counts (Rany 27 Nov: in 08.13 for an 11.00 shift showed 6.13 hours, now her real time).

-- One person's day, one row per scheduled work block (kind 'jadwal'), plus a row for
-- any work outside the schedule ('di_luar_jadwal'), or one 'izin' row on approved leave.
-- Scans are grouped into sessions (Masuk to Pulang); each session goes to the block it
-- overlaps most (or the nearest block starting within 2 hours). p_now decides whether a
-- missing scan is already missing or simply has not happened yet.
-- flags: terlambat, tidak_hadir, tidak_scan_pulang, tidak_scan_kembali, istirahat_lebih,
--        pulang_awal, pulang_lewat (10 to 59 minutes after the end), lembur, di_luar_jadwal,
--        sedang_bekerja, sedang_istirahat, hadir_sebelum_pos (scheduled day before the POS start),
--        pulang_otomatis (no Pulang scan by 23:59: closed at the shift's end, see below).
-- Rounding to the shift (Glenn, 30 Nov 2026), for one session in a scheduled block: Masuk up to 60
-- minutes before the start or within att_late_minutes after it counts from the start (earlier
-- than that, the real time); Pulang from the end until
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
        -- Only an arrival up to 60 minutes early rounds to the start (audit, 1 Dec 2026): someone in
        -- hours before the start is working another shift, so the real time counts.
        cin := case when r.s_in >= r.bs - interval '60 minutes' and r.s_in <= r.bs + make_interval(mins => st.att_late_minutes)
                    then r.bs else r.s_in end;
        cout := case when pulang >= r.be and pulang < r.be + make_interval(mins => st.att_overtime_after) then r.be else pulang end;
        cb := case when break_min > 0 and break_min <= r.break_minutes + 5 then r.break_minutes else break_min end;
        worked_min := greatest(floor(extract(epoch from (cout - cin)) / 60)::int - cb, 0);
      end if;
    end if;
    flags := f;
    return next;
  end loop;
end $$;
