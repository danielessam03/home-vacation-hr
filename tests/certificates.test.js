/* Best performer certificates (v3.74, A4 landscape): node tests/certificates.test.js
   Extracts the live code from index.html (buildKpiBoards, kpiPodium, performerCerts, performerCertHtml) and checks:
   1. buildKpiBoards gives exactly the leaderboard the KPI page gave before it was shared (the old in-page code is kept
      below as legacyBoards) over 400 random months — sales leads, exempt, inactive, pending/rejected, ties, deal values;
   2. the podium: first and second place, equal points = same place, nobody without points;
   3. certificate data: numbers HV-BPM-YYYY-MM-P (+A/B when a place is shared), names, gender;
   4. the printable page: one A4 page per certificate, names escaped, Arabic wording by gender, art pieces optional.
   Synthetic data only (no real names). */
const fs = require('fs');
const path = require('path');
const assert = require('assert');

const html = fs.readFileSync(path.join(__dirname, '..', 'index.html'), 'utf8');
const grab = (from, to) => { const a = html.indexOf(from); const b = html.indexOf(to, a); assert(a >= 0 && b > a, 'code not found: ' + from); return html.slice(a, b); };
const code = [
  grab('const r2 = ', '\n') ,
  grab('function isSalesLeadEmp(', '/* ----'),
  grab('function buildKpiBoards(', '/** Opens the print window'),
].join('\n');
const lib = new Function(code + '\nreturn { buildKpiBoards, kpiPodium, performerCerts, performerCertHtml, CERT_MONTHS, r2 };')();
const { buildKpiBoards, kpiPodium, performerCerts, performerCertHtml, r2 } = lib;

let checks = 0;
const ok = (cond, msg) => { assert(cond, msg); checks++; };
const eq = (a, b, msg) => { assert.deepStrictEqual(a, b, msg); checks++; };

/* ---------------------------------------------------------------- the KPI page's own code before v3.74 (reference) */
function legacyBoards({ entries, metrics, att, data, eName }) {
  const empById = (id) => data.employees.find((e) => e.id === id);
  const metricById = (id) => metrics.find((x) => x.id === id);
  const points = (en) => { const mt = metricById(en.metric_id); if (!mt) return 0; return r2(Number(en.quantity) * Number(mt.points_per_unit) + (Number(en.value_egp) || 0) / 1000000 * Number(mt.value_points_per_million)); };
  const deptOf = (e) => data.departments.find((d) => d.id === e.department_id);
  const isSales = (e) => { const d = deptOf(e); return !!((d && /sales|مبيعات/i.test(d.name_en + ' ' + d.name_ar)) || /sales/i.test(e.job_title_en || '') || /مبيعات/.test(e.job_title_ar || '')); };
  const isSalesLead = (e) => isSales(e) && (data.employees.some((x) => x.status === 'active' && x.manager_id === e.id) || /leader|manager|head|supervisor|director/i.test(e.job_title_en || '') || /مدير|قائد|رئيس|مشرف/.test(e.job_title_ar || ''));
  const isSalesRep = (e) => isSales(e) && !isSalesLead(e);
  const catOf = (mt) => (mt && mt.category) || 'sales';
  const build = (empFilter, metricFilter, withAttendance) => {
    const acc = {};
    const row = (id) => acc[id] = acc[id] || { employee_id: id, points: 0, value: 0, counts: {}, cats: {}, onTime: 0, late: 0 };
    for (const e of data.employees.filter((x) => x.status === 'active' && empFilter(x))) row(e.id);
    for (const en of (entries || []).filter((x) => x.status === 'approved')) {
      const mt = metricById(en.metric_id); const emp = empById(en.employee_id);
      if (!mt || !emp || emp.status !== 'active' || !empFilter(emp) || !metricFilter(mt)) continue;
      const a = row(en.employee_id); const p = points(en);
      a.points = r2(a.points + p); a.value += Number(en.value_egp) || 0;
      a.counts[mt.code] = (a.counts[mt.code] || 0) + Number(en.quantity);
      a.cats[catOf(mt)] = r2((a.cats[catOf(mt)] || 0) + p);
    }
    const otm = metrics.find((m) => m.code === 'on_time_day' && m.is_active);
    if (withAttendance && otm) for (const r of att) {
      const emp = empById(r.employee_id); if (!emp || emp.status !== 'active' || !empFilter(emp)) continue;
      const a = row(r.employee_id); const p = r2(Number(r.on_time_days) * Number(otm.points_per_unit));
      a.onTime = Number(r.on_time_days); a.late = Number(r.late_days);
      a.points = r2(a.points + p); a.cats.attendance = r2((a.cats.attendance || 0) + p);
    }
    return Object.values(acc).sort((a, b) => b.points - a.points || eName(empById(a.employee_id)).localeCompare(eName(empById(b.employee_id))));
  };
  return { sales: build(isSalesRep, (mt) => catOf(mt) === 'sales', false), company: build((e) => !e.attendance_exempt && !isSalesLead(e), () => true, true) };
}

/* ---------------------------------------------------------------- random months */
let seed = 20261129;
const rnd = () => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648; };
const pick = (a) => a[Math.floor(rnd() * a.length)];
function randomMonth() {
  const departments = [{ id: 'd1', name_en: 'Sales', name_ar: 'المبيعات' }, { id: 'd2', name_en: 'Operations', name_ar: 'التشغيل' }, { id: 'd3', name_en: 'Maintenance', name_ar: 'الصيانة' }];
  const titles = ['Sales Representative', 'Sales Team Leader', 'Admin', 'Data Entry', '', 'Sales Manager', 'Technician'];
  const employees = Array.from({ length: 4 + Math.floor(rnd() * 12) }, (_, i) => ({
    id: 'e' + i, full_name_en: pick(['Ali', 'Mona', 'Sara', 'Omar', 'Hana', 'Karim', 'Nour', 'Ziad']) + ' ' + i, full_name_ar: 'موظف ' + i,
    status: rnd() < 0.85 ? 'active' : 'terminated', attendance_exempt: rnd() < 0.1, department_id: pick(['d1', 'd2', 'd3', null]),
    job_title_en: pick(titles), job_title_ar: '', manager_id: null, gender: pick(['male', 'female', null]),
  }));
  employees.forEach((e) => { if (rnd() < 0.25) e.manager_id = pick(employees).id; });
  const metrics = [
    { id: 'm1', code: 'lead', category: 'sales', points_per_unit: '1.00', value_points_per_million: '0', is_active: true },
    { id: 'm2', code: 'closing', category: 'sales', points_per_unit: '50.00', value_points_per_million: '2.5', is_active: true },
    { id: 'm3', code: 'maintenance_task', category: 'maintenance', points_per_unit: '3', value_points_per_million: '0', is_active: true },
    { id: 'm4', code: 'kudos', category: 'general', points_per_unit: '5', value_points_per_million: '0', is_active: rnd() < 0.8 },
    { id: 'm5', code: 'on_time_day', category: 'attendance', points_per_unit: pick(['1.00', '0.5', '2']), value_points_per_million: '0', is_active: rnd() < 0.9 },
    { id: 'm6', code: 'ops_listing_ready', category: null, points_per_unit: '1.5', value_points_per_million: '0', is_active: true },
  ];
  const entries = Array.from({ length: Math.floor(rnd() * 40) }, (_, i) => ({
    id: 'k' + i, employee_id: rnd() < 0.95 ? pick(employees).id : 'ghost', metric_id: rnd() < 0.97 ? pick(metrics).id : 'gone',
    quantity: String(1 + Math.floor(rnd() * 4)), value_egp: rnd() < 0.2 ? String(Math.floor(rnd() * 5e6)) : null,
    status: pick(['approved', 'approved', 'approved', 'pending', 'rejected']),
  }));
  const att = employees.filter(() => rnd() < 0.7).map((e) => ({ employee_id: e.id, on_time_days: Math.floor(rnd() * 23), late_days: Math.floor(rnd() * 5) }));
  return { employees, departments, metrics, entries, att };
}

/* ---------------------------------------------------------------- 1. same boards as before */
for (let n = 0; n < 400; n++) {
  const d = randomMonth();
  const eName = (e) => (e ? e.full_name_en : '—');
  const old = legacyBoards({ entries: d.entries, metrics: d.metrics, att: d.att, data: d, eName });
  const neu = buildKpiBoards({ entries: d.entries, metrics: d.metrics, att: d.att, employees: d.employees, departments: d.departments, nameOf: (id) => eName(d.employees.find((e) => e.id === id)) });
  eq(neu.sales, old.sales, 'sales board differs (month ' + n + ')');
  eq(neu.company, old.company, 'company board differs (month ' + n + ')');
}
ok(buildKpiBoards({ entries: null, metrics: [], att: null, employees: [], departments: [], nameOf: () => '' }).company.length === 0, 'empty month');

/* ---------------------------------------------------------------- 2. podium */
const B = (...pts) => pts.map((p, i) => ({ employee_id: 'e' + i, points: p }));
const places = (b) => kpiPodium(b).map((x) => x.employee_id + ':' + x.place);
eq(places([]), [], 'no one');
eq(places(B(0, 0, 0)), [], 'nobody has points');
eq(places(B(12)), ['e0:1'], 'only one person');
eq(places(B(12, 0)), ['e0:1'], 'second has no points');
eq(places(B(193, 79, 69)), ['e0:1', 'e1:2'], 'normal month');
eq(places(B(50, 50, 40)), ['e0:1', 'e1:1'], 'tie for first: both first, nobody second');
eq(places(B(50, 40, 40, 30)), ['e0:1', 'e1:2', 'e2:2'], 'tie for second: both second');
eq(places(B(50, 50, 50)), ['e0:1', 'e1:1', 'e2:1'], 'three-way tie');
eq(places(B(7.5, 7.25)), ['e0:1', 'e1:2'], 'decimal points');

/* ---------------------------------------------------------------- 3. certificate data */
const emps = [
  { id: 'e0', full_name_en: 'Mona Adel', full_name_ar: 'منى عادل', gender: 'female' },
  { id: 'e1', full_name_en: 'Omar Said', full_name_ar: '', gender: 'male' },
  { id: 'e2', full_name_en: '', full_name_ar: 'كريم', gender: null },
];
let certs = performerCerts(kpiPodium(B(193, 79, 3)), emps, 2026, 10);
eq(certs.map((c) => c.no), ['HV-BPM-2026-10-1', 'HV-BPM-2026-10-2'], 'certificate numbers');
eq([certs[0].nameEn, certs[0].nameAr, certs[0].gender, certs[0].points, certs[0].place], ['Mona Adel', 'منى عادل', 'female', 193, 1], 'first place data');
certs = performerCerts(kpiPodium(B(50, 50, 40)), emps, 2027, 1);
eq(certs.map((c) => c.no), ['HV-BPM-2027-01-1A', 'HV-BPM-2027-01-1B'], 'shared first place numbers');
certs = performerCerts(kpiPodium(B(50, 40, 40)), emps, 2026, 12);
eq(certs.map((c) => c.no), ['HV-BPM-2026-12-1', 'HV-BPM-2026-12-2A', 'HV-BPM-2026-12-2B'], 'shared second place numbers');
eq(performerCerts([{ employee_id: 'gone', points: 5, place: 1 }], emps, 2026, 10)[0].nameEn, '', 'employee missing from the list');
/* a shared place is numbered by English name + id, not by screen order or language: same numbers whoever prints */
const tie = [{ employee_id: 'e1', points: 50, place: 1 }, { employee_id: 'e0', points: 50, place: 1 }];
const byId = (list) => Object.fromEntries(list.map((c) => [c.nameEn, c.no]));
eq(byId(performerCerts(tie, emps, 2026, 10)), byId(performerCerts(tie.concat().reverse(), emps, 2026, 10)), 'shared place: numbers do not depend on the order');
eq(performerCerts(tie, emps, 2026, 10).map((c) => c.nameEn + '=' + c.no), ['Omar Said=HV-BPM-2026-10-1B', 'Mona Adel=HV-BPM-2026-10-1A'], 'shared place: A goes to the first English name');
/* 30 people sharing first place: every number is different */
const many = Array.from({ length: 30 }, (_, i) => ({ id: 'x' + i, full_name_en: 'Person ' + String(i).padStart(2, '0') }));
const manyNos = performerCerts(many.map((e) => ({ employee_id: e.id, points: 22, place: 1 })), many, 2026, 10).map((c) => c.no);
ok(new Set(manyNos).size === 30 && manyNos.includes('HV-BPM-2026-10-1Z') && manyNos.includes('HV-BPM-2026-10-127'), 'large tie: all numbers unique');

/* ---------------------------------------------------------------- 4. the printable page */
const art = { logo: 'L.webp', lines: 'lines.png', sun: 'sun.webp', gull: 'gull.webp', beach: 'beach.webp' };
const mk = (over) => ({ place: 1, nameEn: 'Mona Adel', nameAr: 'منى عادل', gender: 'female', points: 193, y: 2026, m: 10, no: 'HV-BPM-2026-10-1', ...over });
let page = performerCertHtml([mk(), mk({ place: 2, nameEn: 'Omar Said', nameAr: 'عمر سعيد', gender: 'male', points: 79.5, no: 'HV-BPM-2026-10-2' })], art, '1 November 2026', false);
ok((page.match(/<section class="page p/g) || []).length === 2, 'one page per certificate');
ok(page.includes('@page{size:A4 landscape;margin:0}'), 'A4 landscape, no margins');
ok(page.includes('المدير التنفيذي') && page.includes('مدير الموارد البشرية'), 'signature titles (the Arabic CEO title used in the app)');
ok(page.includes('Mona Adel') && page.includes('منى عادل') && page.includes('Omar Said'), 'names');
ok(page.includes('FIRST PLACE · OCTOBER 2026') && page.includes('SECOND PLACE · OCTOBER 2026'), 'place and month (English)');
ok(page.includes('المركز الأول · أكتوبر 2026') && page.includes('المركز الثاني · أكتوبر 2026'), 'place and month (Arabic)');
ok(page.includes('تقديراً لأدائها المتميز والتزامها') && page.includes('وحصولها على'), 'Arabic wording for a woman');
ok(page.includes('تقديراً لأدائه المتميز والتزامه') && page.includes('وحصوله على'), 'Arabic wording for a man');
ok(page.includes('193&nbsp;points') && page.includes('79.5&nbsp;points') && page.includes('193&nbsp;نقطة'), 'points, kept on one line');
ok(page.includes('HV-BPM-2026-10-1') && page.includes('Issued 1 November 2026'), 'certificate number and date');
['L.webp', 'lines.png', 'sun.webp', 'gull.webp', 'beach.webp'].forEach((f) => ok(page.includes('src="' + f + '"'), 'art piece ' + f));
ok(!/undefined|NaN|\[object/.test(page), 'no undefined / NaN in the page');
ok(page.includes('window.print()') && page.includes('document.fonts'), 'prints once the fonts are ready');
page = performerCertHtml([mk({ gender: null, nameEn: 'Sam' })], { logo: 'small.webp' }, 'x', true);
ok(page.includes('تقديراً للأداء المتميز والالتزام') && page.includes('والحصول على'), 'neutral Arabic wording without a gender');
ok(page.includes('class="logo lockup"') && !page.includes('class="lines"') && !page.includes('class="beach"'), 'offline: small logo, no drawing');
ok(page.includes('<body class="nobeach">') && page.includes('.nobeach .meta{color:#5b6b75'), 'offline: the certificate number stays readable without the sea');
page = performerCertHtml([mk({ nameEn: '<img src=x onerror=alert(1)>', nameAr: '"><script>bad()</script>' })], art, 'x', false);
ok(!page.includes('<img src=x') && !page.includes('<script>bad') && page.includes('&lt;img src=x onerror=alert(1)&gt;'), 'names are escaped');
page = performerCertHtml([mk({ nameAr: 'Mona Adel' })], art, 'x', false);
ok(page.includes('class="nm-en"') && !page.includes('class="nm-ar'), 'an Arabic name equal to the English one is shown once');
page = performerCertHtml([mk({ nameEn: 'Mohamed Abdelrahman Abdelaziz Elsayed Mahmoud', nameAr: 'محمد عبد الرحمن عبد العزيز السيد محمود' })], art, 'x', false);
ok(page.includes('class="nm-en s3"') && page.includes('class="nm-ar s2"') && page.includes('function shrink()'), 'long names are made smaller (and shrunk to one line)');
page = performerCertHtml([mk({ nameEn: '' })], art, 'x', false);
ok(!page.includes('class="nm-en') && page.includes('class="nm-ar"'), 'Arabic name only');
/* v3.81: the PDF maker draws the page in a hidden frame — no auto-print there, and it tells the parent when it is ready */
page = performerCertHtml([mk()], art, 'x', false, true);
ok(!page.includes('setTimeout(function(){window.print()}') && page.includes('hv-cert-ready'), 'noPrint page: no auto-print, ready message');
ok(performerCertHtml([mk()], art, 'x', false).includes('setTimeout(function(){window.print()}'), 'print page still auto-prints');
for (let m = 1; m <= 12; m++) ok(performerCertHtml([mk({ m })], art, 'x', false).includes(lib.CERT_MONTHS.ar[m - 1] + ' 2026'), 'month ' + m);

console.log('certificates: all ' + checks + ' checks passed');
