'use strict';
(() => {
 const $ = id => document.getElementById(id);
 const token = () => sessionStorage.getItem('dyad-viewer-token');
 const fmtClock = new Intl.DateTimeFormat(undefined, {hour:'numeric',minute:'2-digit'});
 const fmtDay = new Intl.DateTimeFormat(undefined, {month:'short',day:'numeric'});

 let lastRange = null, lastKey = '', lastReport = null, busy = false;
 let mainHitBoxes = [], hourlyHitBoxes = [], vectorHitBoxes = [];
 const vectorVisible = {flow: true, external: true, research: true};
 let vectorsHidden = false;
 try { vectorsHidden = localStorage.getItem('dyad-focus-vectors-hidden') === '1'; } catch {}
 const VECTOR_META = [
  {key: 'flow', label: 'Flow', color: '#34d399'},
  {key: 'research', label: 'Inward', color: '#38bdf8'},
  {key: 'external', label: 'Outward', color: '#f59e0b'},
 ];

 function syncVectorsCollapsed() {
  const body = $('focusVectorsBody');
  const btn = $('focusVectorsHideBtn');
  if (body) body.hidden = vectorsHidden;
  if (btn) {
   btn.textContent = vectorsHidden ? 'Show' : 'Hide';
   btn.setAttribute('aria-expanded', String(!vectorsHidden));
  }
 }

 function scoreColor(score) {
  if (score >= 85) return '#34d399';
  if (score >= 70) return '#4ade80';
  if (score >= 52) return '#fac733';
  if (score >= 38) return '#fb923c';
  return '#fb7185';
 }

 function fmtDur(ms) {
  const s = Math.max(0, Math.round((ms || 0) / 1000));
  if (s >= 3600) return `${Math.floor(s / 3600)}h ${Math.floor((s % 3600) / 60)}m`;
  if (s >= 60) return `${Math.floor(s / 60)}m`;
  return `${s}s`;
 }

 function dayStartMinutes() {
  const raw = $('dayStart')?.value || '07:00';
  const [h, m] = raw.split(':').map(Number);
  return (Number.isFinite(h) ? h : 7) * 60 + (Number.isFinite(m) ? m : 0);
 }

 function prepCanvas(canvas, cssHeight) {
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const w = Math.max(260, Math.floor(canvas.clientWidth || canvas.parentElement?.clientWidth || 640));
  const h = cssHeight;
  canvas.width = Math.round(w * dpr);
  canvas.height = Math.round(h * dpr);
  canvas.style.height = h + 'px';
  const ctx = canvas.getContext('2d');
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, w, h);
  return {ctx, w, h};
 }

 function drawMainChart(report, hoverIdx = -1) {
  const canvas = $('focusMainChart');
  if (!canvas || !report) return;
  const {ctx, w, h} = prepCanvas(canvas, 210);
  const pad = {l: 36, r: 14, t: 16, b: 28};
  const pw = w - pad.l - pad.r, ph = h - pad.t - pad.b;
  mainHitBoxes = [];

  const isMultiDay = (report.end - report.start) > 93_600_000;
  const rows = isMultiDay ? (report.daily || []) : (report.buckets || []);

  // Horizontal grid + 70 "Doing well" dashed line
  ctx.font = '10px -apple-system, BlinkMacSystemFont, sans-serif';
  ctx.textAlign = 'right';
  ctx.textBaseline = 'middle';
  for (const val of [0, 50, 70, 100]) {
   const y = pad.t + ph * (1 - val / 100);
   ctx.save();
   ctx.beginPath();
   ctx.moveTo(pad.l, y);
   ctx.lineTo(w - pad.r, y);
   if (val === 70) {
    ctx.setLineDash([4, 4]);
    ctx.strokeStyle = 'rgba(52, 211, 153, 0.45)';
    ctx.fillStyle = '#6ee7b7';
   } else {
    ctx.strokeStyle = 'rgba(136, 178, 255, 0.12)';
    ctx.fillStyle = 'rgba(148, 163, 184, 0.72)';
   }
   ctx.lineWidth = 1;
   ctx.stroke();
   ctx.fillText(String(val), pad.l - 6, y);
   ctx.restore();
  }

  if (!rows.length) {
   ctx.fillStyle = 'rgba(148, 163, 184, 0.78)';
   ctx.textAlign = 'center';
   ctx.font = '12px -apple-system, BlinkMacSystemFont, sans-serif';
   ctx.fillText('No focus activity recorded in this range.', pad.l + pw / 2, pad.t + ph / 2);
   return;
  }

  if (isMultiDay) {
   $('focusMainEyebrow').textContent = 'DAILY FOCUS TREND';
   $('focusMainTitle').textContent = `Daily average score · ${rows.length} days`;
   const slotW = pw / rows.length;
   const barW = Math.max(6, Math.min(40, slotW * 0.72));
   const labelStep = Math.max(1, Math.ceil(rows.length / Math.floor(pw / 54)));

   rows.forEach((d, idx) => {
    const cx = pad.l + (idx + 0.5) * slotW;
    const x = cx - barW / 2;
    const barH = Math.max(4, (d.avg_score / 100) * ph);
    const y = pad.t + ph - barH;
    const col = scoreColor(d.avg_score);
    const isH = idx === hoverIdx;

    if (isH) {
     ctx.fillStyle = 'rgba(255,255,255,0.06)';
     ctx.fillRect(pad.l + idx * slotW, pad.t, slotW, ph);
    }
    ctx.fillStyle = col;
    ctx.globalAlpha = isH ? 1.0 : (hoverIdx >= 0 ? 0.45 : 0.85);
    ctx.beginPath();
    ctx.roundRect(x, y, barW, barH, [4, 4, 1, 1]);
    ctx.fill();
    if (isH) {
     ctx.strokeStyle = 'rgba(255,255,255,0.9)';
     ctx.lineWidth = 1.2;
     ctx.stroke();
    }
    ctx.globalAlpha = 1;

    if (idx % labelStep === 0 || idx === rows.length - 1) {
     ctx.fillStyle = 'rgba(186, 204, 228, 0.78)';
     ctx.textAlign = 'center';
     ctx.textBaseline = 'top';
     ctx.fillText(fmtDay.format(new Date(d.date + 'T12:00:00')), cx, h - pad.b + 8);
    }
    mainHitBoxes.push({
     x: pad.l + idx * slotW, w: slotW, idx,
     tip: `${d.date} · Focus ${d.avg_score}/100 (${d.verdict})\nActive: ${fmtDur(d.active_ms)} · Doing well: ${fmtDur(d.good_ms)} · Off track: ${fmtDur(d.off_ms)}\nCreate ${fmtDur(d.creating_ms)} · Comms ${fmtDur(d.comms_ms)} · Distract ${fmtDur(d.distraction_ms)} · ${d.avg_osc.toFixed(2)} sw/m`,
    });
   });
  } else {
   $('focusMainEyebrow').textContent = '5-MINUTE FOCUS TIMELINE';
   $('focusMainTitle').textContent = `Focus score over time · ${rows.length} active 5m windows`;
   const span = Math.max(300_000, report.end - report.start);
   const totalSlots = Math.max(1, Math.ceil(span / 300_000));
   const barW = Math.max(2.5, Math.min(18, (pw / totalSlots) * 0.82));

   rows.forEach((b, idx) => {
    const frac = (b.start - report.start) / span;
    const x = pad.l + frac * pw;
    const barH = Math.max(3, (b.score / 100) * ph);
    const y = pad.t + ph - barH;
    const col = scoreColor(b.score);
    const isH = idx === hoverIdx;

    if (isH) {
     ctx.fillStyle = 'rgba(255,255,255,0.08)';
     ctx.fillRect(x - 1, pad.t, barW + 2, ph);
    }
    ctx.fillStyle = col;
    ctx.globalAlpha = isH ? 1.0 : (hoverIdx >= 0 ? 0.42 : 0.86);
    ctx.beginPath();
    ctx.roundRect(x, y, barW, barH, [2.5, 2.5, 1, 1]);
    ctx.fill();
    if (isH) {
     ctx.strokeStyle = 'rgba(255,255,255,0.92)';
     ctx.lineWidth = 1;
     ctx.stroke();
    }
    ctx.globalAlpha = 1;

    mainHitBoxes.push({
     x: x - 2, w: Math.max(barW + 4, 8), idx,
     tip: `${fmtClock.format(b.start)}–${fmtClock.format(b.end)} · Focus ${b.score}/100 (${b.verdict})\n${b.dominant_context || 'Active'} · ${fmtDur(b.active_ms)}\nCreate ${Math.round(b.creation_frac * 100)}% · Comms ${Math.round(b.comms_frac * 100)}% · Ops ${Math.round(b.ops_frac * 100)}% · Distract ${Math.round(b.distraction_frac * 100)}% · ${b.osc_per_min.toFixed(1)} sw/m`,
    });
   });

   // X-axis clock ticks
   const tickCount = Math.min(8, Math.max(3, Math.floor(pw / 85)));
   ctx.fillStyle = 'rgba(186, 204, 228, 0.76)';
   ctx.textAlign = 'center';
   ctx.textBaseline = 'top';
   for (let i = 0; i <= tickCount; i++) {
    const t = report.start + (span * i) / tickCount;
    const x = pad.l + (pw * i) / tickCount;
    ctx.fillText(fmtClock.format(t), x, h - pad.b + 8);
   }
  }
 }

 function drawHourlyChart(report, hoverIdx = -1) {
  const canvas = $('focusHourlyChart');
  if (!canvas || !report) return;
  const {ctx, w, h} = prepCanvas(canvas, 190);
  const pad = {l: 32, r: 10, t: 14, b: 26};
  const pw = w - pad.l - pad.r, ph = h - pad.t - pad.b;
  hourlyHitBoxes = [];

  const hours = report.hourly || [];
  ctx.font = '10px -apple-system, BlinkMacSystemFont, sans-serif';
  ctx.textAlign = 'right';
  ctx.textBaseline = 'middle';
  for (const val of [0, 50, 70, 100]) {
   const y = pad.t + ph * (1 - val / 100);
   ctx.save();
   ctx.beginPath();
   ctx.moveTo(pad.l, y);
   ctx.lineTo(w - pad.r, y);
   if (val === 70) {
    ctx.setLineDash([3, 3]);
    ctx.strokeStyle = 'rgba(52, 211, 153, 0.42)';
    ctx.fillStyle = '#6ee7b7';
   } else {
    ctx.strokeStyle = 'rgba(136, 178, 255, 0.11)';
    ctx.fillStyle = 'rgba(148, 163, 184, 0.72)';
   }
   ctx.stroke();
   ctx.fillText(String(val), pad.l - 5, y);
   ctx.restore();
  }

  const slotW = pw / Math.max(1, hours.length);
  const barW = Math.max(5, slotW * 0.7);
  hours.forEach((row, idx) => {
   const cx = pad.l + (idx + 0.5) * slotW;
   const x = cx - barW / 2;
   const isH = idx === hoverIdx;
   if (row.avg_score !== null && row.avg_score !== undefined) {
    const barH = Math.max(3, (row.avg_score / 100) * ph);
    const y = pad.t + ph - barH;
    ctx.fillStyle = scoreColor(row.avg_score);
    ctx.globalAlpha = isH ? 1.0 : (hoverIdx >= 0 ? 0.42 : 0.85);
    ctx.beginPath();
    ctx.roundRect(x, y, barW, barH, [3, 3, 1, 1]);
    ctx.fill();
    if (isH) {
     ctx.strokeStyle = 'rgba(255,255,255,0.9)';
     ctx.lineWidth = 1;
     ctx.stroke();
    }
    ctx.globalAlpha = 1;
   } else {
    ctx.fillStyle = 'rgba(148, 163, 184, 0.18)';
    ctx.fillRect(x, pad.t + ph - 2, barW, 2);
   }
   if (idx % 3 === 0) {
    ctx.fillStyle = 'rgba(186, 204, 228, 0.75)';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'top';
    ctx.fillText(`${String(row.hour).padStart(2, '0')}h`, cx, h - pad.b + 7);
   }
   hourlyHitBoxes.push({
    x: pad.l + idx * slotW, w: slotW, idx,
    tip: row.avg_score != null
     ? `${String(row.hour).padStart(2, '0')}:00–${String((row.hour + 1) % 24).padStart(2, '0')}:00 · Avg Focus ${row.avg_score}/100\n${fmtDur(row.active_ms)} active across ${row.buckets} windows`
     : `${String(row.hour).padStart(2, '0')}:00 · No activity recorded`,
   });
  });
 }

 function formatVectorDetail(d, isIntraday = false) {
  if (!d) return 'Hover any point for archetype and component breakdown.';
  const prefix = isIntraday ? `${d.date} ${d.label} (cumulative)` : d.date;
  const maxBit = d.longest_cr_m != null ? `, max ${d.longest_cr_m}m` : '';
  return `${prefix} · ${d.archetype} — Flow ${Math.round(d.flow)} (${d.deep15_share}% ≥15m${maxBit}, ${d.derails_n} derails, ${d.yt_tet_breaks} YT/Tet breaks) · Inward ${Math.round(d.research)} (${d.write_synth_m}m writing, ${d.read_m}m reading, ${d.ai_explore_m}m AI) · Outward ${Math.round(d.external)} (${d.ship_ops_m}m ship/ops, ${d.outbound_comms_m}m comms)`;
 }

 function renderVectorToggles() {
  const wrap = $('focusVectorsToggles');
  if (!wrap) return;
  wrap.replaceChildren(...VECTOR_META.map(v => {
   const btn = document.createElement('button');
   btn.type = 'button';
   btn.className = 'focus-vector-toggle' + (vectorVisible[v.key] ? '' : ' is-off');
   const dot = document.createElement('i');
   dot.style.background = v.color;
   btn.append(dot, document.createTextNode(v.label));
   btn.addEventListener('click', () => {
    vectorVisible[v.key] = !vectorVisible[v.key];
    renderVectorToggles();
    if (lastReport) drawVectorsChart(lastReport);
   });
   return btn;
  }));
 }

 function drawVectorsChart(report, hoverIdx = -1) {
  syncVectorsCollapsed();
  if (vectorsHidden) return;
  const canvas = $('focusVectorsChart');
  if (!canvas || !report) return;
  const vec = report.vectors || {};
  const dailyRows = vec.daily || [];
  const intradayRows = vec.intraday || [];
  const useIntraday = dailyRows.length <= 1 && intradayRows.length >= 2;
  const rows = useIntraday ? intradayRows : dailyRows;
  const titleEl = $('focusVectorsTitle');
  if (titleEl) {
   titleEl.textContent = useIntraday
    ? 'Over the day · Flow · Inward · Outward'
    : 'Flow · Inward · Outward';
  }
  const {ctx, w, h} = prepCanvas(canvas, 215);
  vectorHitBoxes = [];

  const detailEl = $('focusVectorsDetail');
  if (!rows.length) {
   ctx.fillStyle = 'rgba(148, 163, 184, 0.78)';
   ctx.textAlign = 'center';
   ctx.font = '12px -apple-system, BlinkMacSystemFont, sans-serif';
   ctx.fillText('No 3-vector activity recorded in this range.', w / 2, h / 2);
   if (detailEl) detailEl.textContent = 'No qualifying days in selected range.';
   return;
  }

  // Fallback horizontal 3-vector bar view when only 1 point exists
  if (rows.length === 1) {
   const d = rows[0];
   if (detailEl) detailEl.textContent = formatVectorDetail(d, false);
   const pad = {l: 146, r: 44, t: 22, b: 22};
   const pw = Math.max(80, w - pad.l - pad.r);
   const rowGap = (h - pad.t - pad.b) / 3;
   const barH = Math.min(28, rowGap * 0.56);

   ctx.font = '10px -apple-system, BlinkMacSystemFont, sans-serif';
   for (const val of [0, 25, 50, 60, 75, 100]) {
    const x = pad.l + (val / 100) * pw;
    ctx.save();
    ctx.beginPath();
    ctx.moveTo(x, pad.t - 6);
    ctx.lineTo(x, h - pad.b + 4);
    ctx.strokeStyle = val === 60 ? 'rgba(52, 211, 153, 0.35)' : 'rgba(136, 178, 255, 0.12)';
    if (val === 60) ctx.setLineDash([4, 4]);
    ctx.stroke();
    ctx.fillStyle = 'rgba(148, 163, 184, 0.72)';
    ctx.textAlign = 'center';
    ctx.fillText(String(val), x, h - 7);
    ctx.restore();
   }

   VECTOR_META.forEach((v, idx) => {
    const val = Math.max(0, Math.min(100, Number(d[v.key] || 0)));
    const cy = pad.t + (idx + 0.5) * rowGap;
    const y = cy - barH / 2;
    ctx.fillStyle = 'rgba(148, 163, 184, 0.14)';
    ctx.beginPath();
    ctx.roundRect(pad.l, y, pw, barH, 5);
    ctx.fill();

    if (vectorVisible[v.key]) {
     ctx.fillStyle = v.color;
     ctx.globalAlpha = hoverIdx === idx ? 1 : 0.88;
     ctx.beginPath();
     ctx.roundRect(pad.l, y, Math.max(4, (val / 100) * pw), barH, 5);
     ctx.fill();
     ctx.globalAlpha = 1;
    }

    ctx.fillStyle = 'rgba(226, 232, 240, 0.92)';
    ctx.font = '600 12px -apple-system, BlinkMacSystemFont, sans-serif';
    ctx.textAlign = 'right';
    ctx.textBaseline = 'middle';
    ctx.fillText(v.label, pad.l - 12, cy);

    ctx.fillStyle = v.color;
    ctx.textAlign = 'left';
    ctx.fillText(`${Math.round(val)}`, pad.l + pw + 10, cy);
   });
   vectorHitBoxes.push({x: pad.l, w: pw, idx: 0, tip: formatVectorDetail(d)});
   return;
  }

  // Multi-day 3-curve line chart
  const pad = {l: 36, r: 16, t: 16, b: 28};
  const pw = w - pad.l - pad.r, ph = h - pad.t - pad.b;

  ctx.font = '10px -apple-system, BlinkMacSystemFont, sans-serif';
  ctx.textAlign = 'right';
  ctx.textBaseline = 'middle';
  for (const val of [0, 25, 50, 60, 75, 100]) {
   const y = pad.t + ph * (1 - val / 100);
   ctx.save();
   ctx.beginPath();
   ctx.moveTo(pad.l, y);
   ctx.lineTo(w - pad.r, y);
   if (val === 60) {
    ctx.setLineDash([4, 4]);
    ctx.strokeStyle = 'rgba(52, 211, 153, 0.35)';
    ctx.fillStyle = '#6ee7b7';
   } else {
    ctx.strokeStyle = 'rgba(136, 178, 255, 0.12)';
    ctx.fillStyle = 'rgba(148, 163, 184, 0.72)';
   }
   ctx.lineWidth = 1;
   ctx.stroke();
   if (val !== 60) ctx.fillText(String(val), pad.l - 6, y);
   ctx.restore();
  }

  const slotW = pw / rows.length;
  const xOf = idx => pad.l + (idx + 0.5) * slotW;
  const yOf = val => pad.t + ph * (1 - Math.max(0, Math.min(100, val)) / 100);

  if (hoverIdx >= 0 && hoverIdx < rows.length) {
   const hx = xOf(hoverIdx);
   ctx.save();
   ctx.beginPath();
   ctx.moveTo(hx, pad.t);
   ctx.lineTo(hx, pad.t + ph);
   ctx.strokeStyle = 'rgba(226, 232, 240, 0.45)';
   ctx.setLineDash([3, 3]);
   ctx.stroke();
   ctx.restore();
   if (detailEl) detailEl.textContent = formatVectorDetail(rows[hoverIdx], useIntraday);
  } else if (detailEl) {
   const latest = rows[rows.length - 1];
   detailEl.textContent = useIntraday
    ? `So far (${latest.label}): ${formatVectorDetail(latest, true)}`
    : `Latest (${latest.date}): ${formatVectorDetail(latest, false)}`;
  }

  for (const v of VECTOR_META) {
   if (!vectorVisible[v.key]) continue;
   ctx.save();
   ctx.beginPath();
   rows.forEach((d, idx) => {
    const x = xOf(idx), y = yOf(d[v.key] || 0);
    if (idx === 0) ctx.moveTo(x, y);
    else ctx.lineTo(x, y);
   });
   ctx.strokeStyle = v.color;
   ctx.lineWidth = 2.2;
   ctx.lineJoin = 'round';
   ctx.lineCap = 'round';
   ctx.stroke();

   rows.forEach((d, idx) => {
    const isH = idx === hoverIdx;
    if (rows.length > 28 && !isH) return;
    const x = xOf(idx), y = yOf(d[v.key] || 0);
    ctx.beginPath();
    ctx.arc(x, y, isH ? 4.4 : 2.6, 0, Math.PI * 2);
    ctx.fillStyle = v.color;
    ctx.fill();
    if (isH) {
     ctx.strokeStyle = '#0b101b';
     ctx.lineWidth = 1.5;
     ctx.stroke();
    }
   });
   ctx.restore();
  }

  const labelStep = Math.max(1, Math.ceil(rows.length / Math.floor(pw / 54)));
  rows.forEach((d, idx) => {
   const cx = xOf(idx);
   const tickText = useIntraday ? d.label : d.date.slice(5);
   if (idx % labelStep === 0 || idx === rows.length - 1) {
    ctx.fillStyle = 'rgba(186, 204, 228, 0.78)';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'top';
    ctx.font = '10px -apple-system, BlinkMacSystemFont, sans-serif';
    ctx.fillText(tickText, cx, pad.t + ph + 7);
   }
   const hdr = useIntraday ? `${d.date} · ${d.label} · ${d.archetype}` : `${d.date} · ${d.archetype}`;
   vectorHitBoxes.push({
    x: pad.l + idx * slotW,
    w: slotW,
    idx,
    tip: `${hdr}\nFlow: ${Math.round(d.flow)} (${d.deep15_share}% ≥15m, ${d.derails_n} derails, ${d.yt_tet_breaks} YT/Tet breaks)\nInward: ${Math.round(d.research)} (${d.write_synth_m}m writing, ${d.read_m}m reading, ${d.ai_explore_m}m AI)\nOutward: ${Math.round(d.external)} (${d.ship_ops_m}m ship/ops, ${d.outbound_comms_m}m comms)`,
   });
  });
 }

 function bindCanvasHover(canvasId, getBoxes, redraw) {
  const canvas = $(canvasId);
  if (!canvas) return;
  let lastIdx = -1;
  canvas.addEventListener('mousemove', e => {
   const rect = canvas.getBoundingClientRect();
   const x = e.clientX - rect.left;
   const boxes = getBoxes();
   const hit = boxes.find(b => x >= b.x && x <= b.x + b.w);
   const idx = hit ? hit.idx : -1;
   if (idx !== lastIdx) {
    lastIdx = idx;
    if (lastReport) redraw(lastReport, idx);
   }
   if (hit && window.DyadUI?.show) {
    window.DyadUI.show(canvas, hit.tip, undefined, 'top', e.clientX, e.clientY);
   } else if (window.DyadUI?.hide) {
    window.DyadUI.hide();
   }
  });
  canvas.addEventListener('mouseleave', () => {
   if (lastIdx !== -1) {
    lastIdx = -1;
    if (lastReport) redraw(lastReport, -1);
   }
   window.DyadUI?.hide?.();
  });
 }

 function renderReport(report) {
  lastReport = report;
  const s = report.summary || {};
  const active = s.active_ms || 0;
  const verdictEl = $('focusHeadlineVerdict');
  verdictEl.textContent = active ? `${s.avg_score}/100 · ${s.verdict}` : 'No data';
  verdictEl.style.color = active ? scoreColor(s.avg_score) : '';

  const avgEl = $('focusAvgScore');
  avgEl.textContent = active ? `${s.avg_score}` : '—';
  avgEl.style.color = active ? scoreColor(s.avg_score) : '';
  $('focusAvgDetail').textContent = active ? `${s.verdict} · ${fmtDur(active)} active` : 'No active periods';

  $('focusGoodTime').textContent = active ? fmtDur(s.good_ms) : '—';
  $('focusGoodPct').textContent = active ? `${Math.round((s.good_ms / active) * 100)}% of active time` : '—';

  $('focusDistractTime').textContent = active ? fmtDur(s.distraction_ms) : '—';
  $('focusDistractPct').textContent = active ? `${Math.round((s.distraction_ms / active) * 100)}% of active time` : '—';

  $('focusAvgOsc').textContent = active ? `${s.avg_osc.toFixed(2)}/m` : '—';
  $('focusThrashCount').textContent = s.thrash_buckets ? `${s.thrash_buckets} thrashing windows` : 'Steady switching';

  $('focusUpdated').textContent = `Updated ${fmtClock.format(report.now || Date.now())}`;
  $('focusUpdated').classList.remove('is-loading');

  // Legend row under main chart
  const legend = $('focusMainLegend');
  legend.replaceChildren(...[
   ['#34d399', '85–100 Locked in'],
   ['#4ade80', '70–84 Doing well'],
   ['#fac733', '52–69 Doing okay'],
   ['#fb923c', '38–51 Slipping / Scattered'],
   ['#fb7185', '0–37 Off track'],
  ].map(([c, lbl]) => {
   const span = document.createElement('span');
   const dot = document.createElement('i');
   dot.style.background = c;
   span.append(dot, document.createTextNode(lbl));
   return span;
  }));

  // Work mode bar + legend
  $('focusMixTotal').textContent = active ? fmtDur(active) : '—';
  const modes = [
   ['Creating', s.creating_ms || 0, '#34d399'],
   ['Comms', s.comms_ms || 0, '#60bffa'],
   ['Ops', s.ops_ms || 0, '#94a3b8'],
   ['Distracted', s.distraction_ms || 0, '#fb7185'],
  ];
  const bar = $('focusModeBar');
  bar.replaceChildren(...modes.filter(m => m[1] > 0).map(([lbl, ms, col]) => {
   const seg = document.createElement('div');
   seg.style.width = `${(ms / Math.max(1, active)) * 100}%`;
   seg.style.background = col;
   seg.title = `${lbl}: ${fmtDur(ms)} (${Math.round((ms / Math.max(1, active)) * 100)}%)`;
   return seg;
  }));
  const mLeg = $('focusModeLegend');
  mLeg.replaceChildren(...modes.map(([lbl, ms, col]) => {
   const sp = document.createElement('span');
   const dot = document.createElement('i');
   dot.style.background = col;
   const pct = active ? Math.round((ms / active) * 100) : 0;
   sp.append(dot, document.createTextNode(`${lbl} ${pct}% (${fmtDur(ms)})`));
   return sp;
  }));

  // Top contexts table
  const tbody = $('focusContexts');
  const rows = (report.contexts || []).map(c => {
   const tr = document.createElement('tr');
   const tdName = document.createElement('td');
   tdName.textContent = c.name;
   const tdTime = document.createElement('td');
   tdTime.textContent = fmtDur(c.active_ms);
   const tdScore = document.createElement('td');
   const badge = document.createElement('span');
   badge.className = 'focus-score-badge';
   badge.textContent = String(c.avg_score);
   badge.style.color = scoreColor(c.avg_score);
   badge.style.borderColor = scoreColor(c.avg_score);
   tdScore.append(badge);
   tr.append(tdName, tdTime, tdScore);
   return tr;
  });
  if (!rows.length) {
   const tr = document.createElement('tr');
   const td = document.createElement('td');
   td.colSpan = 3;
   td.textContent = 'No contexts recorded in this range.';
   tr.append(td);
   rows.push(tr);
  }
  tbody.replaceChildren(...rows);

  // 3-Vector summary header + chart
  const vs = (report.vectors && report.vectors.summary) || {};
  const vSumEl = $('focusVectorsSummary');
  if (vSumEl) {
   if (vs.days_count) {
    vSumEl.replaceChildren();
    const mkStat = (lbl, val, col) => {
     const sp = document.createElement('span');
     sp.style.color = col;
     sp.style.fontWeight = '600';
     sp.textContent = `${lbl} ${Math.round(val)}`;
     return sp;
    };
    const badge = document.createElement('span');
    badge.className = 'focus-arch-badge';
    badge.textContent = vs.dominant_archetype || '—';
    vSumEl.append(
     mkStat('Flow', vs.avg_flow, '#34d399'),
     document.createTextNode('·'),
     mkStat('Inward', vs.avg_research, '#38bdf8'),
     document.createTextNode('·'),
     mkStat('Outward', vs.avg_external, '#f59e0b'),
     badge
    );
   } else {
    vSumEl.textContent = 'No data';
   }
  }
  renderVectorToggles();

  drawMainChart(report);
  drawVectorsChart(report);
  drawHourlyChart(report);
 }

 async function loadFocus(force = false) {
  const view = $('focusView');
  if (!view || view.hidden || !lastRange || busy) return;
  const tok = token();
  if (!tok) return;
  const dsm = dayStartMinutes();
  const k = `${lastRange.start}|${lastRange.end}|${dsm}`;
  if (!force && k === lastKey && lastReport) {
   drawMainChart(lastReport);
   drawVectorsChart(lastReport);
   drawHourlyChart(lastReport);
   return;
  }
  busy = true;
  $('focusUpdated').textContent = 'Loading focus score…';
  $('focusUpdated').classList.add('is-loading');
  $('focusError').hidden = true;
  try {
   const res = await fetch(`/api/focus?start=${lastRange.start}&end=${lastRange.end}&day_start_minutes=${dsm}`, {
    headers: {Authorization: 'Bearer ' + tok},
    cache: 'no-store',
   });
   if (!res.ok) throw new Error(`Could not load focus report (${res.status})`);
   const data = await res.json();
   lastKey = k;
   renderReport(data);
  } catch (err) {
   $('focusError').hidden = false;
   $('focusError').textContent = err.message;
   $('focusUpdated').textContent = 'Error';
   $('focusUpdated').classList.remove('is-loading');
  } finally {
   busy = false;
  }
 }

 bindCanvasHover('focusMainChart', () => mainHitBoxes, drawMainChart);
 bindCanvasHover('focusVectorsChart', () => vectorHitBoxes, drawVectorsChart);
 bindCanvasHover('focusHourlyChart', () => hourlyHitBoxes, drawHourlyChart);

 $('focusVectorsHideBtn')?.addEventListener('click', () => {
  vectorsHidden = !vectorsHidden;
  try { localStorage.setItem('dyad-focus-vectors-hidden', vectorsHidden ? '1' : '0'); } catch {}
  syncVectorsCollapsed();
  if (!vectorsHidden && lastReport) drawVectorsChart(lastReport);
 });
 syncVectorsCollapsed();

 document.addEventListener('dyad-range', e => {
  lastRange = {start: e.detail.start, end: e.detail.end};
  if (!$('focusView')?.hidden) loadFocus(Boolean(e.detail.force));
 });
 document.addEventListener('dyad-tab', e => {
  if (e.detail.view === 'focus') loadFocus(true);
 });
 window.addEventListener('resize', () => {
  if (!$('focusView')?.hidden && lastReport) {
   drawMainChart(lastReport);
   drawVectorsChart(lastReport);
   drawHourlyChart(lastReport);
  }
 });
})();
