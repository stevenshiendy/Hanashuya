// Slip gaji (Glenn, 1 Jan 2027): Tim > Slip gaji on the owner page. Pick a person and a month, add
// the real bukti transfer from the bank app, and download one slip as PDF (or PNG) for WhatsApp.
// The amounts come from payFigures (att-gaji-xlsx.js), the same calculation as the Gaji sheet.
// Nothing is stored: the bukti transfer stays in this browser, and the PDF is made here.
import { $, esc, busy, notice, rupiah } from './lib.js';
import { monthPeriod, periodTitle, employerOf, employerMode, payFigures } from './att-gaji-xlsx.js';

const SANS = 'HS Slip Sans', SERIF = 'HS Slip Serif';
// Drawn on canvas, so the brand colours are written here (the same values as tokens.css).
const INK = '#5D210C', MUTED = '#7A4A38', RULE = '#E4D3BB', PAPER = '#FFFAEE', MAROON = '#7B0202', RED = '#A30007';
const W = 540, PAD = 40, SCALE = 2;
const MONTHS = ['Januari', 'Februari', 'Maret', 'April', 'Mei', 'Juni', 'Juli', 'Agustus', 'September', 'Oktober', 'November', 'Desember'];
const monthName = (m) => MONTHS[Number(m.slice(5)) - 1];
const shortDay = (d) => `${Number(d.slice(8))} ${MONTHS[Number(d.slice(5, 7)) - 1].slice(0, 3)}`;
const ymd = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Jakarta' }).format(new Date());
const lastMonth = () => { const [y, m] = ymd().split('-').map(Number); return new Date(Date.UTC(y, m - 2, 1)).toISOString().slice(0, 7); };

let assets = null;
function loadAssets() {
  assets ||= (async () => {
    const face = (name, file, weight) => new FontFace(name, `url(${new URL(`../fonts/${file}`, import.meta.url).href})`, { weight }).load();
    const [a, b, logo] = await Promise.all([face(SANS, 'dmsans.woff2', '100 1000'), face(SERIF, 'cinzel.woff2', '400 900'),
      loadImage(new URL('../img/logotype-cream.webp', import.meta.url).href)]);
    document.fonts.add(a); document.fonts.add(b);
    return { logo };
  })().catch((e) => { assets = null; throw e; });
  return assets;
}
const loadImage = (src) => new Promise((ok, fail) => {
  const im = new Image();
  im.onload = () => ok(im);
  im.onerror = () => fail(new Error('Gambar tidak bisa dibuka. Pakai file PNG atau JPG.'));
  im.src = src;
});

// The money lines of one slip. They always add up to the total: single lines are rounded to whole
// rupiah, and the rounding difference goes to the pro-rata line.
export function slipLines(f, pp = {}, { bonus = 0, kasbon = 0 } = {}) {
  const lines = [], add = (label, amount) => { const v = Math.round(amount); if (v) lines.push({ label, amount: v }); };
  let flex = 0;
  if (f.harian) add(`Gaji harian (${f.counted} hari)`, f.perDay * f.counted);
  else {
    add('Gaji pokok', pp.base_salary || 0);
    const out = [[f.alpha, 'alpha'], [f.izin, 'izin'], [f.training, 'training'], [f.open, 'belum lewat']].filter(([n]) => n).map(([n, l]) => `${n} ${l}`);
    if (f.counted < f.nDays && pp.base_salary) { add(`Hari tidak dihitung (${out.join(', ')})`, -f.perDay * (f.nDays - f.counted)); flex = lines.length - 1; }
  }
  add(`Hari lebih (${f.extra} hari)`, f.extraPay);
  add(`Fee training (${f.training} hari)`, f.training * f.fee);
  add('Staff meal', f.meal);
  add('Transportasi', f.transport);
  add(`Lembur (${f.otHours.toLocaleString('id-ID')} jam)`, f.overtime);
  add('Bonus', bonus);
  for (const x of f.late) add(`Potongan telat ${shortDay(x.date)} (${x.min} menit)`, -x.fine);
  add('Kasbon', -kasbon);
  const total = f.total + bonus - kasbon, diff = total - lines.reduce((a, x) => a + x.amount, 0);
  if (diff && lines[flex]) lines[flex].amount += diff;
  return { lines, total };
}

// s: { name, employer, month, from, to, bank, account, holder, figures, lines, total, proof (Image or null) }
export async function drawSlip(s) {
  const { logo } = await loadAssets();
  const cv = document.createElement('canvas'), c = cv.getContext('2d');
  const font = (size, weight = 400, face = SANS) => { c.font = `${weight} ${size}px "${face}"`; };
  const wrap = (text, max) => {
    const out = []; let line = '';
    for (const w of String(text).split(' ')) { const t = line ? `${line} ${w}` : w; if (line && c.measureText(t).width > max) { out.push(line); line = w; } else line = t; }
    return [...out, line];
  };
  const inner = W - 2 * PAD;
  // Two passes with the same code: the first measures the height, the second draws.
  const paint = (draw) => {
    let y = 32;
    const text = (t, x, yy, color, align = 'left') => { if (!draw) return; c.fillStyle = color; c.textAlign = align; c.textBaseline = 'alphabetic'; c.fillText(t, x, yy); };
    const para = (t, size, lh, color, weight, face) => { font(size, weight, face); for (const l of wrap(t, inner)) { y += lh; text(l, PAD, y - lh * 0.28, color); } };
    const row = (label, value, strong) => {
      font(strong ? 19 : 16, strong ? 700 : 600); const vw = c.measureText(value).width, vl = vw > inner * 0.62 ? wrap(value, inner * 0.62) : [value];
      const used = Math.max(...vl.map((l) => c.measureText(l).width));
      font(strong ? 19 : 16, strong ? 700 : 400); const ll = wrap(label, inner - used - 20);
      const h = Math.max(vl.length, ll.length) * 24 + 19;
      ll.forEach((l, i) => text(l, PAD, y + 27 + i * 24, strong ? RED : MUTED));
      font(strong ? 19 : 16, strong ? 700 : 600); vl.forEach((l, i) => text(l, W - PAD, y + 27 + i * 24, strong ? RED : INK, 'right'));
      y += h;
      if (draw && !strong) { c.fillStyle = RULE; c.fillRect(PAD, y - 1, inner, 1); }
    };
    const title = (t, gap = 26) => { y += gap; para(t, 18, 27, INK, 600, SERIF); y += 6; };

    if (draw) { c.fillStyle = MAROON; c.fillRect(0, 0, W, headH); }
    if (s.employer === 'Hanashuya') { const lw = 34 * logo.naturalWidth / logo.naturalHeight; if (draw) c.drawImage(logo, PAD, y, lw, 34); y += 34; }
    else para(s.employer, 22, 34, PAPER, 600, SERIF);
    y += 26;
    para(`Terima kasih, ${s.name.split(' ')[0]}`, 27, 34, PAPER, 600, SERIF);
    y += 6; para(`untuk kerja kerasnya di bulan ${monthName(s.month)}.`, 16, 24, PAPER, 400);
    y += 16; para(rupiah(s.total), 42, 50, PAPER, 600);
    y += 8;
    if (s.account) { para(`ke rekening ${s.bank ? `${s.bank} ` : ''}•••• ${s.account.slice(-4)}`, 16, 24, PAPER, 400); para(`a.n. ${s.holder || s.name}`, 16, 24, PAPER, 400); }
    y += 32;
    if (!draw) headH = y;

    title(`Slip gaji ${monthName(s.month)} ${s.month.slice(0, 4)}`, 28);
    row('Nama', s.name);
    row('Periode', periodTitle(s.from, s.to));
    const f = s.figures;
    row('Kehadiran', [[f.on, 'masuk'], [f.off, 'libur'], [f.izin, 'izin'], [f.alpha, 'alpha']].filter(([n], i) => n || !i).map(([n, l]) => `${n} hari ${l}`).join(', '));
    title('Rincian');
    for (const l of s.lines) row(l.label, l.amount < 0 ? `−${rupiah(-l.amount)}` : rupiah(l.amount));
    y += 5; row('Total diterima', rupiah(s.total), true);
    if (f.fine) { y += 12; para('Potongan telat Rp500 per menit dari jam mulai shift, bila telat lebih dari 10 menit. Maksimal Rp50.000 per hari.', 14, 21, MUTED, 400); }
    if (s.proof) {
      title('Bukti transfer'); y += 8;
      const h = inner * s.proof.naturalHeight / s.proof.naturalWidth;
      if (draw) { c.fillStyle = '#fff'; c.fillRect(PAD, y, inner, h); c.drawImage(s.proof, PAD, y, inner, h); c.strokeStyle = RULE; c.lineWidth = 1; c.strokeRect(PAD + 0.5, y + 0.5, inner - 1, h - 1); }
      y += h;
    }
    return y + 32;
  };
  let headH = 0;
  const H = Math.ceil(paint(false));
  cv.width = W * SCALE; cv.height = H * SCALE;
  c.scale(SCALE, SCALE); c.imageSmoothingQuality = 'high';
  c.fillStyle = PAPER; c.fillRect(0, 0, W, H);
  paint(true);
  return cv;
}

const toBlob = (cv, type, q) => new Promise((ok, fail) => cv.toBlob((b) => (b ? ok(b) : fail(new Error('Slip tidak bisa dibuat di browser ini.'))), type, q));

// A one-page PDF around the drawn slip (no PDF library needed): the page is as tall as the slip.
export async function slipPdf(cv) {
  const jpg = new Uint8Array(await (await toBlob(cv, 'image/jpeg', 0.94)).arrayBuffer());
  const w = cv.width / SCALE, h = cv.height / SCALE, enc = new TextEncoder(), parts = [], at = [];
  let size = 0;
  const put = (x) => { const b = typeof x === 'string' ? enc.encode(x) : x; parts.push(b); size += b.length; };
  const obj = (n, head, data) => { at[n] = size; put(`${n} 0 obj\n${head}\n`); if (data) { put('stream\n'); put(data); put('\nendstream\n'); } put('endobj\n'); };
  const draw = enc.encode(`q ${w} 0 0 ${h} 0 0 cm /S Do Q`);
  put('%PDF-1.4\n');
  obj(1, '<< /Type /Catalog /Pages 2 0 R >>');
  obj(2, '<< /Type /Pages /Kids [3 0 R] /Count 1 >>');
  obj(3, `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${w} ${h}] /Resources << /XObject << /S 5 0 R >> >> /Contents 4 0 R >>`);
  obj(4, `<< /Length ${draw.length} >>`, draw);
  obj(5, `<< /Type /XObject /Subtype /Image /Width ${cv.width} /Height ${cv.height} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ${jpg.length} >>`, jpg);
  const xref = size;
  put(`xref\n0 6\n0000000000 65535 f \n${[1, 2, 3, 4, 5].map((n) => `${String(at[n]).padStart(10, '0')} 00000 n \n`).join('')}trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`);
  return new Blob(parts, { type: 'application/pdf' });
}

function save(blob, name) {
  const a = document.createElement('a'); a.href = URL.createObjectURL(blob); a.download = name;
  document.body.append(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 60000);
}

export async function mountSlipGaji(panel, { rpc }) {
  panel.innerHTML = '<div class="panel stack" aria-busy="true"><div class="skeleton"></div><div class="skeleton"></div></div>';
  let staff, pay;
  try { [staff, pay] = await Promise.all([rpc('att_staff_list'), rpc('owner_pay_list')]); }
  catch (e) { panel.innerHTML = `<div class="notice notice-error" role="alert">${esc(e.message)}</div>`; return; }
  const payOf = Object.fromEntries(pay.map((x) => [x.staff_id, x]));
  staff = staff.filter((x) => payOf[x.id]);
  if (!staff.length) { panel.innerHTML = '<section class="panel stack"><h1>Slip gaji</h1><p class="muted">Belum ada akun staf.</p></section>'; return; }
  panel.innerHTML = `
  <section class="panel stack" aria-labelledby="sg-t">
    <h1 id="sg-t">Slip gaji</h1>
    <p class="muted">Satu slip untuk satu orang, dengan bukti transfer asli dari aplikasi bank. Hitungannya sama dengan sheet Gaji di Rekap bulanan.</p>
    <div class="row">
      <label class="field"><span>Staf</span><select id="sg-staff">${staff.map((x) => `<option value="${esc(x.id)}">${esc(x.full_name || x.name)}</option>`).join('')}</select></label>
      <label class="field"><span>Bulan</span><input type="month" id="sg-month" value="${lastMonth()}"></label>
      <label class="field"><span>Bonus (Rp)</span><input type="text" id="sg-bonus" inputmode="numeric" autocomplete="off" placeholder="0"></label>
      <label class="field"><span>Kasbon (Rp)</span><input type="text" id="sg-kasbon" inputmode="numeric" autocomplete="off" placeholder="0"></label>
    </div>
    <div class="row">
      <button class="btn btn-quiet" type="button" id="sg-pick">Pilih bukti transfer</button>
      <input type="file" id="sg-file" accept="image/png,image/jpeg,image/webp" aria-label="Bukti transfer" hidden>
      <span class="muted small" id="sg-file-name">Belum ada bukti transfer.</span>
      <button class="btn btn-quiet" type="button" id="sg-file-x" hidden>Hapus bukti</button>
    </div>
    <div class="notice" id="sg-msg" hidden></div>
    <div class="row">
      <button class="btn" type="button" id="sg-pdf" disabled>Unduh PDF</button>
      <button class="btn btn-quiet" type="button" id="sg-png" disabled>Unduh gambar</button>
    </div>
    <p class="muted small">Bukti transfer tidak disimpan di server. Slip berisi gaji dan nomor rekening: kirim hanya ke orangnya.</p>
    <div id="sg-prev" aria-live="polite"></div>
  </section>`;
  const el = (id) => $(`#sg-${id}`, panel);
  const money = (id) => Number(el(id).value.replace(/\D/g, '')) || 0;
  let proof = null, cur = null, turn = 0, url = '', timer = 0, recap = null;
  const ready = (on) => { el('pdf').disabled = el('png').disabled = !on; };
  const clearProof = () => { proof = null; el('file').value = ''; el('file-name').textContent = 'Belum ada bukti transfer.'; el('file-x').hidden = true; };

  const render = async () => {
    const my = ++turn; ready(false); cur = null; el('msg').hidden = true;
    const id = el('staff').value, month = el('month').value, person = staff.find((x) => x.id === id), pp = payOf[id];
    if (!/^\d{4}-\d{2}$/.test(month)) { el('prev').innerHTML = ''; notice(el('msg'), 'Pilih bulannya.'); return; }
    const employer = employerOf(person), [from, to] = monthPeriod(month, employerMode(employer)), today = ymd();
    try {
      const key = `${id}|${from}|${to}`;
      if (recap?.key !== key) {
        const p = (await rpc('att_recap_range', { p_from: from, p_to: to, p_staff: id })).people.find((x) => x.id === id);
        if (my !== turn) return;
        recap = { key, p };
      }
      const p = recap.p;
      if (!p) throw new Error('Presensi staf ini tidak ditemukan.');
      const figures = payFigures(p, pp, { from, to, today });
      const { lines, total } = slipLines(figures, pp, { bonus: money('bonus'), kasbon: money('kasbon') });
      const cv = await drawSlip({ name: person.full_name || person.name, employer, month, from, to, figures, lines, total, proof,
        bank: person.bank_name || p.bank_name, account: person.bank_account || p.bank_account, holder: person.bank_holder || p.bank_holder });
      const png = await toBlob(cv, 'image/png');
      if (my !== turn) return;
      if (url) URL.revokeObjectURL(url);
      url = URL.createObjectURL(png);
      el('prev').innerHTML = `<img src="${url}" alt="Slip gaji ${esc(person.full_name || person.name)}, total ${rupiah(total)}" style="display:block;width:100%;max-width:${W}px;height:auto">`;
      const warn = [];
      if (to >= today) warn.push('Periode ini belum selesai, jadi totalnya masih bisa berubah.');
      if (!pp.base_salary && !pp.day_rate) warn.push('Gaji pokok belum diisi di Per staf > Gaji.');
      const wait = (p.overtime_candidate_min || 0) - (p.overtime_approved_min || 0);
      if (wait > 0) warn.push(`Lembur ${wait} menit tidak dihitung: masih menunggu persetujuan, atau sudah ditolak. Cek di Tim > Lembur.`);
      if (total < 0) warn.push('Totalnya minus. Cek kasbon.');
      if (warn.length) notice(el('msg'), warn.join(' '), 'warn');
      cur = { cv, png, base: `slip-gaji-${(person.full_name || person.name).toLowerCase().replace(/[^a-z0-9]+/g, '-')}-${month}` };
      ready(true);
    } catch (e) { if (my === turn) { el('prev').innerHTML = ''; notice(el('msg'), e.message); } }
  };

  // Another person or month never keeps the last bukti transfer: it belongs to one payment.
  for (const id of ['staff', 'month']) el(id).addEventListener('change', () => { clearProof(); el('bonus').value = el('kasbon').value = ''; render(); });
  for (const id of ['bonus', 'kasbon']) el(id).addEventListener('input', () => {
    const n = money(id); el(id).value = n ? n.toLocaleString('id-ID') : '';
    ready(false); clearTimeout(timer); timer = setTimeout(render, 350);
  });
  el('pick').addEventListener('click', () => el('file').click());
  el('file-x').addEventListener('click', () => { clearProof(); render(); });
  el('file').addEventListener('change', async () => {
    const file = el('file').files[0]; if (!file) return;
    const src = URL.createObjectURL(file);
    try {
      const im = await loadImage(src);
      if (im.naturalHeight > im.naturalWidth * 6) throw new Error('Gambar terlalu panjang. Pakai bukti transfer satu transaksi saja.');
      proof = im; el('file-name').textContent = file.name; el('file-x').hidden = false;
      await render();
    } catch (e) { clearProof(); await render(); notice(el('msg'), e.message); }
    finally { URL.revokeObjectURL(src); }
  });
  el('pdf').addEventListener('click', async (e) => {
    if (!cur) return;
    const b = e.currentTarget, { cv, base } = cur; busy(b, true, 'Menyiapkan…');
    try { save(await slipPdf(cv), `${base}.pdf`); } catch (err) { notice(el('msg'), err.message); }
    busy(b, false);
  });
  el('png').addEventListener('click', () => { if (cur) save(cur.png, `${cur.base}.png`); });
  return render();
}
