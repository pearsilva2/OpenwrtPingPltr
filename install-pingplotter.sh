#!/bin/sh
if command -v apk >/dev/null; then
  apk update && (apk add mtr || apk add mtr-json)
else
  opkg update && (opkg install mtr || opkg install mtr-json)
fi
mkdir -p /usr/share/luci/menu.d /usr/share/rpcd/acl.d /www/luci-static/resources/view/pingplotter
cat << 'FILE_EOF' > /usr/bin/pingplot-probe.sh
#!/bin/sh
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
TARGET=$(echo "$1" | tr -cd 'a-zA-Z0-9.:-')
[ -z "$TARGET" ] && echo '{"error":"Alvo invalido"}' && exit 1

TS=$(date +%s)
mtr -r -n -c 1 -G 1 -G 1 -G 1 "$TARGET" 2>/dev/null | awk -v ts="$TS" '
BEGIN { printf "{\"ts\":%s,\"hops\":[", ts; first=1 }
/^[[:space:]]*[0-9]+\.\|--/ {
    hop = $1
    sub(/\..*/, "", hop)
    ip = $2
    loss = $3
    sub(/%/, "", loss)
    last = $5 + 0
    if (!first) printf ","
    printf "{\"hop\":%d,\"ip\":\"%s\",\"loss\":%.1f,\"rtt\":%.2f}", hop, ip, loss+0, last
    first=0
}
END { printf "]}\n" }
'

FILE_EOF
cat << 'FILE_EOF' > /usr/share/luci/menu.d/luci-app-pingplotter.json
{
"admin/network/pingplotter": {
"title": "PingPlotter",
"order": 95,
"action": {
"type": "view",
"path": "pingplotter/index"
},
"depends": {
"acl": [ "luci-app-pingplotter" ]
}
}
}

FILE_EOF
cat << 'FILE_EOF' > /usr/share/rpcd/acl.d/luci-app-pingplotter.json
{
"luci-app-pingplotter": {
"description": "Acesso ao PingPlotter integrado na LuCI",
"read": {
"file": {
"/usr/bin/pingplot-probe.sh": [ "exec" ]
}
}
}
}

FILE_EOF
cat << 'FILE_EOF' > /www/luci-static/resources/view/pingplotter/index.js
'use strict';
'require view';
'require fs';

return view.extend({
  handleSaveApply: null,
  handleSave: null,
  handleReset: null,

  render: function() {
    var state = {
      running: false, inFlight: false, timer: null,
      target: '1.1.1.1', intervalMs: 1000, maxSamples: 120,
      selectedHop: null, userPinnedHop: false,
      hops: {}, maxHop: 0, hoverIdx: -1
    };

    var targetInput = E('input', {
      'type': 'text', 'class': 'cbi-input-text', 'value': state.target,
      'placeholder': 'Ex: 1.1.1.1 ou google.com', 'style': 'width: 210px; margin-right: 8px;'
    });
    var intervalSelect = E('select', { 'class': 'cbi-input-select', 'style': 'width: 110px; margin-right: 8px;' }, [
      E('option', { 'value': '1000', 'selected': 'selected' }, 'Cada 1s'), E('option', { 'value': '2000' }, 'Cada 2s'),
      E('option', { 'value': '3000' }, 'Cada 3s'),
      E('option', { 'value': '5000' }, 'Cada 5s'),
      E('option', { 'value': '10000' }, 'Cada 10s')
    ]);
    var historySelect = E('select', { 'class': 'cbi-input-select', 'style': 'width: 135px; margin-right: 10px;' }, [
      E('option', { 'value': '60' }, '60 amostras'),
      E('option', { 'value': '120', 'selected': 'selected' }, '120 amostras'),
      E('option', { 'value': '300' }, '300 amostras')
    ]);
    var btnToggle = E('button', { 'class': 'btn cbi-button cbi-button-apply', 'style': 'margin-right: 6px;' }, 'Iniciar');
    var btnClear = E('button', { 'class': 'btn cbi-button cbi-button-reset' }, 'Limpar');
    var statusBadge = E('span', { 'style': 'margin-left: 12px; font-size: 12px; opacity: 0.85;' }, 'Parado');

    var tbody = E('tbody', {}, [
      E('tr', { 'class': 'tr' }, [
        E('td', { 'class': 'td', 'colspan': '10', 'style': 'text-align:center; padding: 14px; opacity: 0.7;' },
          'Clique em Iniciar para rastrear a rota e medir latencia salto a salto.')
      ])
    ]);
    var chartTitle = E('div', {
      'style': 'font-weight: 600; margin-bottom: 6px; display: flex; justify-content: space-between; align-items: center;'
    }, [
      E('span', {}, 'Grafico de Latencia e Perda de Pacotes'),
      E('span', { 'style': 'font-size: 12px; font-weight: normal; opacity: 0.8;' }, 'Clique em um salto na tabela para inspecionar')
    ]);
    var canvas = E('canvas', {
      'style': 'width: 100%; height: 240px; display: block; border: 1px solid rgba(128,128,128,0.3); border-radius: 4px; background: #0f141b;'
    });

    function formatTime(d) {
      return ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2) + ':' + ('0' + d.getSeconds()).slice(-2);
    }
    function resetData() {
      state.hops = {}; state.maxHop = 0; state.selectedHop = null; state.userPinnedHop = false; state.hoverIdx = -1;
      renderTable(); drawChart();
    }
    function pickDefaultHop() {
      for (var h = state.maxHop; h >= 1; h--) {
        if (state.hops[h] && state.hops[h].ip !== '???') return h;
      }
      return state.maxHop || null;
    }

    function renderTable() {
      while (tbody.firstChild) tbody.removeChild(tbody.firstChild);
      if (state.maxHop === 0) {
        tbody.appendChild(E('tr', { 'class': 'tr' }, [
          E('td', { 'class': 'td', 'colspan': '10', 'style': 'text-align:center; padding: 14px; opacity: 0.7;' },
            state.running ? 'Coletando primeiro ciclo de rota...' : 'Sem dados coletados.')
        ]));
        return;
      }
      var globalMax = 50;
      for (var h = 1; h <= state.maxHop; h++) {
        if (state.hops[h] && state.hops[h].max > globalMax) globalMax = state.hops[h].max;
      }
      for (var i = 1; i <= state.maxHop; i++) {
        var hop = state.hops[i];
        if (!hop) continue;
        var lossPct = hop.sent > 0 ? (hop.lost / hop.sent) * 100 : 0;
        var avg = hop.ok > 0 ? (hop.sum / hop.ok) : null;
        var jitter = hop.jitterCount > 0 ? (hop.jitterSum / hop.jitterCount) : 0;
        var isSelected = (state.selectedHop === i);

        var barCell = E('td', { 'class': 'td', 'style': 'width: 140px; vertical-align: middle;' });
        var barWrap = E('div', { 'style': 'position: relative; height: 14px; background: rgba(128,128,128,0.18); border-radius: 3px; overflow: hidden;' });
        if (hop.ok > 0) {
          var leftPct = Math.min(100, (hop.min / globalMax) * 100);
          var widthPct = Math.max(2, ((hop.max - hop.min) / globalMax) * 100);
          var avgPct = Math.min(98, (avg / globalMax) * 100);
          barWrap.appendChild(E('div', { 'style': 'position:absolute; top:2px; bottom:2px; left:' + leftPct.toFixed(1) + '%; width:' + widthPct.toFixed(1) + '%; background: rgba(56, 189, 248, 0.45); border-radius: 2px;' }));
          barWrap.appendChild(E('div', { 'style': 'position:absolute; top:0; bottom:0; width:2px; left:' + avgPct.toFixed(1) + '%; background: #38bdf8;' }));
        }
        if (lossPct > 0) {
          barWrap.appendChild(E('div', { 'style': 'position:absolute; top:0; bottom:0; right:0; width:' + Math.min(100, lossPct).toFixed(1) + '%; background: rgba(239, 68, 68, 0.55);' }));
        }
        barCell.appendChild(barWrap);

        var tr = E('tr', {
          'class': 'tr',
          'style': 'cursor: pointer;' + (isSelected ? ' background: rgba(56, 189, 248, 0.16); font-weight: 600;' : ''),
          'data-hop': String(i),
          'click': function(ev) {
            state.selectedHop = parseInt(ev.currentTarget.getAttribute('data-hop'), 10);
            state.userPinnedHop = true;
            renderTable(); drawChart();
          }
        }, [
          E('td', { 'class': 'td' }, String(i)),
          E('td', { 'class': 'td', 'style': 'font-family: monospace;' }, hop.ip),
          E('td', { 'class': 'td', 'style': lossPct > 0 ? 'color: #ef4444; font-weight: 700;' : '' }, lossPct.toFixed(1) + '%'),
          E('td', { 'class': 'td' }, String(hop.sent)),
          E('td', { 'class': 'td' }, hop.last !== null ? hop.last.toFixed(1) + ' ms' : 'Perda'),
          E('td', { 'class': 'td' }, avg !== null ? avg.toFixed(1) + ' ms' : '-'),
          E('td', { 'class': 'td' }, hop.ok > 0 ? hop.min.toFixed(1) + ' ms' : '-'),
          E('td', { 'class': 'td' }, hop.ok > 0 ? hop.max.toFixed(1) + ' ms' : '-'),
          E('td', { 'class': 'td' }, hop.jitterCount > 0 ? jitter.toFixed(1) + ' ms' : '-'),
          barCell
        ]);
        tbody.appendChild(tr);
      }
    }
    function getSlotX(index, count, padL, plotW) {
      var slots = Math.max(30, state.maxSamples);
      var step = plotW / (slots - 1);
      return padL + ((slots - count) + index) * step;
    }

    function drawChart() {
      var rect = canvas.getBoundingClientRect();
      var w = rect.width || 800, h = 240, dpr = window.devicePixelRatio || 1;
      canvas.width = w * dpr; canvas.height = h * dpr;
      var ctx = canvas.getContext('2d');
      ctx.scale(dpr, dpr); ctx.clearRect(0, 0, w, h);

      var hop = state.selectedHop ? state.hops[state.selectedHop] : null;
      if (!hop || hop.history.length === 0) {
        chartTitle.firstChild.textContent = 'Grafico de Latencia e Perda de Pacotes';
        ctx.fillStyle = '#94a3b8'; ctx.font = '13px sans-serif'; ctx.textAlign = 'center';
        ctx.fillText('Aguardando amostras para desenhar o grafico...', w / 2, h / 2);
        return;
      }

      var avg = hop.ok > 0 ? (hop.sum / hop.ok) : 0;
      var lossPct = hop.sent > 0 ? (hop.lost / hop.sent) * 100 : 0;
      chartTitle.firstChild.textContent = 'Salto #' + hop.hop + ' (' + hop.ip + ') - Media: ' + avg.toFixed(1) + ' ms | Perda: ' + lossPct.toFixed(1) + '%';

      var padL = 54, padR = 16, padT = 18, padB = 26;
      var plotW = w - padL - padR, plotH = h - padT - padB;
      var hist = hop.history, count = hist.length;

      var maxY = 25;
      for (var i = 0; i < count; i++) {
        if (hist[i].rtt !== null && hist[i].rtt > maxY) maxY = hist[i].rtt;
      }
      maxY = Math.ceil((maxY * 1.2) / 10) * 10;

      ctx.strokeStyle = 'rgba(148, 163, 184, 0.14)'; ctx.lineWidth = 1;
      ctx.fillStyle = '#94a3b8'; ctx.font = '11px monospace'; ctx.textAlign = 'right';
      for (var g = 0; g <= 4; g++) {
        var val = (maxY / 4) * g, y = padT + plotH - (g / 4) * plotH;
        ctx.beginPath(); ctx.moveTo(padL, y); ctx.lineTo(padL + plotW, y); ctx.stroke();
        ctx.fillText(val.toFixed(0) + ' ms', padL - 6, y + 4);
      }

      var slots = Math.max(30, state.maxSamples), stepX = plotW / (slots - 1);
      var barW = Math.max(2, Math.min(6, stepX * 0.65));
      for (var j = 0; j < count; j++) {
        if (hist[j].loss) {
          var lx = getSlotX(j, count, padL, plotW);
          ctx.fillStyle = 'rgba(239, 68, 68, 0.65)';
          ctx.fillRect(lx - barW / 2, padT, barW, plotH);
        }
      }

      if (hop.ok > 0) {
        var avgY = padT + plotH - (avg / maxY) * plotH;
        ctx.save(); ctx.setLineDash([5, 4]); ctx.strokeStyle = 'rgba(250, 204, 21, 0.75)'; ctx.lineWidth = 1.2;
        ctx.beginPath(); ctx.moveTo(padL, avgY); ctx.lineTo(padL + plotW, avgY); ctx.stroke(); ctx.restore();
      }

      var segStart = -1;
      function flushSegment(endIdx) {
        if (segStart < 0 || endIdx < segStart) return;
        var x0 = getSlotX(segStart, count, padL, plotW), x1 = getSlotX(endIdx, count, padL, plotW);
        if (endIdx > segStart) {
          var grad = ctx.createLinearGradient(0, padT, 0, padT + plotH);
          grad.addColorStop(0, 'rgba(56, 189, 248, 0.28)'); grad.addColorStop(1, 'rgba(56, 189, 248, 0.02)');
          ctx.fillStyle = grad; ctx.beginPath(); ctx.moveTo(x0, padT + plotH);
          for (var s = segStart; s <= endIdx; s++) ctx.lineTo(getSlotX(s, count, padL, plotW), padT + plotH - (hist[s].rtt / maxY) * plotH);
          ctx.lineTo(x1, padT + plotH); ctx.closePath(); ctx.fill();
        }
        ctx.strokeStyle = '#38bdf8'; ctx.lineWidth = 2; ctx.beginPath();
        for (var p = segStart; p <= endIdx; p++) {
          var px = getSlotX(p, count, padL, plotW), py = padT + plotH - (hist[p].rtt / maxY) * plotH;
          if (p === segStart) ctx.moveTo(px, py); else ctx.lineTo(px, py);
        }
        ctx.stroke(); segStart = -1;
      }
      for (var k = 0; k < count; k++) {
        if (hist[k].rtt !== null) { if (segStart < 0) segStart = k; } else { flushSegment(k - 1); }
      }
      flushSegment(count - 1);

      ctx.fillStyle = '#7dd3fc';
      for (var m = 0; m < count; m++) {
        if (hist[m].rtt !== null) {
          ctx.beginPath(); ctx.arc(getSlotX(m, count, padL, plotW), padT + plotH - (hist[m].rtt / maxY) * plotH, 2.2, 0, Math.PI * 2); ctx.fill();
        }
      }

      ctx.fillStyle = '#94a3b8'; ctx.font = '11px monospace'; ctx.textAlign = 'left';
      ctx.fillText(hist[0].ts, Math.max(padL, getSlotX(0, count, padL, plotW) - 24), h - 7);
      ctx.textAlign = 'right'; ctx.fillText(hist[count - 1].ts, padL + plotW, h - 7);

      if (state.hoverIdx >= 0 && state.hoverIdx < count) {
        var item = hist[state.hoverIdx], hx = getSlotX(state.hoverIdx, count, padL, plotW);
        ctx.strokeStyle = 'rgba(255,255,255,0.35)'; ctx.lineWidth = 1;
        ctx.beginPath(); ctx.moveTo(hx, padT); ctx.lineTo(hx, padT + plotH); ctx.stroke();
        var label = item.ts + ' | ' + (item.loss ? 'PERDA (100%)' : item.rtt.toFixed(2) + ' ms');
        ctx.font = '12px monospace';
        var tw = ctx.measureText(label).width + 14;
        var tx = Math.min(padL + plotW - tw, Math.max(padL, hx - tw / 2));
        ctx.fillStyle = 'rgba(15, 23, 42, 0.92)'; ctx.fillRect(tx, padT + 4, tw, 22);
        ctx.strokeStyle = item.loss ? '#ef4444' : '#38bdf8'; ctx.strokeRect(tx, padT + 4, tw, 22);
        ctx.fillStyle = '#f8fafc'; ctx.textAlign = 'left'; ctx.fillText(label, tx + 7, padT + 19);
      }
    }
    function runCycle() {
      if (!state.running || state.inFlight) return;
      state.inFlight = true;
      var nowLabel = formatTime(new Date());

      fs.exec('/usr/bin/pingplot-probe.sh', [ state.target ]).then(function(res) {
        if (!state.running) return;
        var data;
        try { data = JSON.parse(res.stdout); } catch (e) { statusBadge.textContent = 'Erro ao ler saida do mtr'; return; }
        if (!data || !data.hops || data.hops.length === 0) { statusBadge.textContent = 'Sem resposta de ' + state.target; return; }

        var seenNow = {}, cycleMaxHop = 0;
        for (var i = 0; i < data.hops.length; i++) {
          var h = data.hops[i];
          seenNow[h.hop] = h;
          if (h.hop > cycleMaxHop) cycleMaxHop = h.hop;
          if (h.hop > state.maxHop) state.maxHop = h.hop;
        }

        for (var idx = 1; idx <= state.maxHop; idx++) {
          if (!state.hops[idx]) {
            state.hops[idx] = { hop: idx, ip: '???', sent: 0, lost: 0, ok: 0, sum: 0, min: Infinity, max: 0, last: null, prevRtt: null, jitterSum: 0, jitterCount: 0, history: [] };
          }
          var entry = state.hops[idx], sample = seenNow[idx];
          if (sample && sample.loss < 100 && sample.ip !== '???') {
            entry.ip = sample.ip; entry.sent++; entry.ok++; entry.sum += sample.rtt; entry.last = sample.rtt;
            if (sample.rtt < entry.min) entry.min = sample.rtt;
            if (sample.rtt > entry.max) entry.max = sample.rtt;
            if (entry.prevRtt !== null) { entry.jitterSum += Math.abs(sample.rtt - entry.prevRtt); entry.jitterCount++; }
            entry.prevRtt = sample.rtt;
            entry.history.push({ rtt: sample.rtt, loss: false, ts: nowLabel });
          } else if (idx <= cycleMaxHop) {
            entry.sent++; entry.lost++; entry.last = null;
            entry.history.push({ rtt: null, loss: true, ts: nowLabel });
          }
          while (entry.history.length > state.maxSamples) entry.history.shift();
        }

        if (!state.userPinnedHop) state.selectedHop = pickDefaultHop();
        statusBadge.textContent = 'Monitorando ' + state.target + ' (' + nowLabel + ')';
        renderTable(); drawChart();
      }).catch(function(err) {
        statusBadge.textContent = 'Falha: ' + (err.message || err);
      }).finally(function() { state.inFlight = false; });
    }

    function start() {
      var t = targetInput.value.trim();
      if (!t) return;
      if (t !== state.target) { state.target = t; resetData(); }
      state.intervalMs = parseInt(intervalSelect.value, 10) || 2000;
      state.maxSamples = parseInt(historySelect.value, 10) || 120;
      state.running = true;
      targetInput.disabled = true; intervalSelect.disabled = true;
      btnToggle.textContent = 'Pausar'; btnToggle.className = 'btn cbi-button cbi-button-negative';
      statusBadge.textContent = 'Iniciando...';
      runCycle();
      state.timer = window.setInterval(runCycle, state.intervalMs);
    }

    function stop() {
      state.running = false;
      if (state.timer) { window.clearInterval(state.timer); state.timer = null; }
      targetInput.disabled = false; intervalSelect.disabled = false;
      btnToggle.textContent = 'Iniciar'; btnToggle.className = 'btn cbi-button cbi-button-apply';
      statusBadge.textContent = 'Pausado';
    }

    btnToggle.addEventListener('click', function() { if (state.running) stop(); else start(); });
    btnClear.addEventListener('click', function() { resetData(); });
    targetInput.addEventListener('keydown', function(ev) { if (ev.key === 'Enter' && !state.running) start(); });
    historySelect.addEventListener('change', function() { state.maxSamples = parseInt(historySelect.value, 10) || 120; drawChart(); });

    canvas.addEventListener('mousemove', function(ev) {
      var hop = state.selectedHop ? state.hops[state.selectedHop] : null;
      if (!hop || hop.history.length === 0) return;
      var rect = canvas.getBoundingClientRect(), padL = 54, padR = 16, plotW = rect.width - padL - padR;
      var slots = Math.max(30, state.maxSamples);
      var slotIdx = Math.round(((ev.clientX - rect.left - padL) / plotW) * (slots - 1));
      var histIdx = slotIdx - (slots - hop.history.length);
      state.hoverIdx = (histIdx >= 0 && histIdx < hop.history.length) ? histIdx : -1;
      drawChart();
    });
    canvas.addEventListener('mouseleave', function() { state.hoverIdx = -1; drawChart(); });
    window.addEventListener('resize', drawChart);

    var table = E('table', { 'class': 'table cbi-section-table' }, [
      E('thead', {}, [ E('tr', { 'class': 'tr table-titles' }, [
        E('th', { 'class': 'th' }, 'Salto'), E('th', { 'class': 'th' }, 'IP / Host'),
        E('th', { 'class': 'th' }, 'Perda'), E('th', { 'class': 'th' }, 'Env'),
        E('th', { 'class': 'th' }, 'Atual'), E('th', { 'class': 'th' }, 'Media'),
        E('th', { 'class': 'th' }, 'Min'), E('th', { 'class': 'th' }, 'Max'),
        E('th', { 'class': 'th' }, 'Jitter'), E('th', { 'class': 'th' }, 'Perfil Visual')
      ]) ]),
      tbody
    ]);

    return E('div', { 'class': 'cbi-map' }, [
      E('h2', {}, 'PingPlotter - Diagnostico de Rota e Latencia'),
      E('div', { 'class': 'cbi-section', 'style': 'padding: 12px;' }, [
        E('div', { 'style': 'display: flex; flex-wrap: wrap; align-items: center; gap: 4px;' }, [
          targetInput, intervalSelect, historySelect, btnToggle, btnClear, statusBadge
        ])
      ]),
      E('div', { 'class': 'cbi-section', 'style': 'padding: 12px;' }, [ chartTitle, canvas ]),
      E('div', { 'class': 'cbi-section', 'style': 'padding: 12px; overflow-x: auto;' }, [ table ])
    ]);
  }
});

FILE_EOF
chmod +x /usr/bin/pingplot-probe.sh
rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/*
/etc/init.d/rpcd restart
for p in /usr/bin/pingplot-probe.sh /usr/share/luci/menu.d/luci-app-pingplotter.json /usr/share/rpcd/acl.d/luci-app-pingplotter.json /www/luci-static/resources/view/pingplotter/; do
  grep -qxF "$p" /etc/sysupgrade.conf 2>/dev/null || echo "$p" >> /etc/sysupgrade.conf
done
echo "Pronto! Faca Logout e Login na LuCI e abra Network -> PingPlotter."
