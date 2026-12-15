'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
'require dom';

const callStatus = rpc.declare({ object: 'luci.gpsntp', method: 'status', expect: { '': {} } });
const callSetGps = rpc.declare({ object: 'luci.gpsntp', method: 'set_gps', params: [ 'mode', 'offset' ] });
const callRestart = rpc.declare({ object: 'luci.gpsntp', method: 'restart', params: [ 'service' ] });

const FIX = { 0: '未知', 1: '未定位', 2: '2D 定位', 3: '3D 定位' };
const STATE = {
	'*': [ '当前同步源', '#2e7d32' ], '+': [ '可用(参与合成)', '#1565c0' ], '-': [ '可用(未选中)', '#757575' ],
	'?': [ '不可达/无数据', '#c62828' ], 'x': [ '判定为错误', '#c62828' ], '~': [ '抖动过大', '#ef6c00' ]
};
const MODE_TXT = { prefer: '主时间源 (prefer)', normal: '普通参与', noselect: '仅监视 (noselect)' };

function fmtOff(s) {
	s = +s;
	if (isNaN(s)) return '-';
	const a = Math.abs(s);
	if (a < 1e-3) return (s * 1e6).toFixed(0) + ' µs';
	if (a < 1) return (s * 1e3).toFixed(2) + ' ms';
	return s.toFixed(3) + ' s';
}

function badge(text, color) {
	return E('span', { 'style': `display:inline-block;padding:1px 8px;border-radius:10px;color:#fff;background:${color};font-size:90%` }, text);
}

function kv(rows) {
	return E('table', { 'class': 'table' }, rows.map(r =>
		E('tr', { 'class': 'tr' }, [ E('td', { 'class': 'td left', 'width': '33%' }, r[0]), E('td', { 'class': 'td left' }, r[1]) ])));
}

function table(head, rows, empty) {
	const t = E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, head.map(h => E('th', { 'class': 'th' }, h)))
	]);
	if (!rows.length)
		t.appendChild(E('tr', { 'class': 'tr placeholder' }, E('td', { 'class': 'td', 'colspan': head.length }, E('em', {}, empty))));
	rows.forEach(r => t.appendChild(E('tr', { 'class': 'tr' }, r.map(c => E('td', { 'class': 'td' }, c)))));
	return t;
}

function gpsSuggestion(st) {
	const conf = st.conf || {};
	const src = (st.sources || []).find(r => r[2] == 'GPS');
	const ss = (st.stats || []).find(r => r[0] == 'GPS');
	const tr = st.tracking || [];
	if (!src || +src[5] == 0) return null;
	if (tr[1] == 'GPS') return null;           /* GPS is reference: no independent comparison */
	const measured = (ss && +ss[1] >= 4) ? +ss[6] : +src[7];
	if (isNaN(measured)) return null;
	return { measured: measured, suggested: (+conf.offset || 0) + measured, samples: ss ? +ss[1] : 0 };
}

return view.extend({
	load: function() { return callStatus(); },

	renderGps: function(st) {
		const g = st.gps || {}, tpv = g.tpv || {}, sky = g.sky || {};
		const sats = (sky.satellites || []).slice().sort((a, b) => (b.ss || 0) - (a.ss || 0));
		const used = sats.filter(s => s.used).length;
		const mode = tpv.mode || 0;
		const fixColor = mode >= 3 ? '#2e7d32' : (mode == 2 ? '#ef6c00' : '#c62828');
		const dev = (g.devices || [])[0] || {};

		const info = kv([
			[ 'gpsd 服务', st.services.gpsd ? badge('运行中', '#2e7d32') : badge('未运行', '#c62828') ],
			[ '接收器', (dev.path || '-') + (dev.driver ? '  (' + dev.driver + ')' : '') ],
			[ '定位状态', badge(FIX[mode] || mode, fixColor) ],
			[ '卫星 (使用 / 可见)', used + ' / ' + sats.length ],
			[ 'GPS UTC 时间', tpv.time || '-' ],
			[ '纬度 / 经度', (tpv.lat != null) ? tpv.lat.toFixed(6) + ' , ' + tpv.lon.toFixed(6) : '-' ],
			[ '海拔', (tpv.altMSL ?? tpv.alt) != null ? (tpv.altMSL ?? tpv.alt).toFixed(1) + ' m' : '-' ]
		]);

		let bars;
		if (!sats.length) {
			bars = E('p', {}, E('em', {}, '暂未搜到卫星：请把 GPS 接收器放到窗边或室外，冷启动首次定位需要 1~15 分钟。'));
		}
		else {
			bars = E('div', { 'style': 'display:flex;align-items:flex-end;gap:4px;height:150px;padding:4px;border-bottom:1px solid #ccc;overflow-x:auto' },
				sats.map(s => {
					const ss = s.ss || 0, h = Math.max(2, Math.min(100, ss / 50 * 100));
					return E('div', { 'style': 'display:flex;flex-direction:column;align-items:center;min-width:26px;height:100%;justify-content:flex-end', 'title': `PRN ${s.PRN}  信噪比 ${ss} dB  仰角 ${s.el ?? '-'}°  方位 ${s.az ?? '-'}°` }, [
						E('small', {}, ss ? String(Math.round(ss)) : ''),
						E('div', { 'style': `width:18px;height:${h}%;background:${s.used ? '#2e7d32' : '#9e9e9e'};border-radius:2px 2px 0 0` }),
						E('small', {}, String(s.PRN))
					]);
				}));
		}

		return E('div', {}, [ info, E('h4', {}, '卫星信噪比 (绿色 = 参与定位，单位 dB)'), bars ]);
	},

	renderChrony: function(st) {
		const tr = st.tracking || [];
		const info = kv([
			[ 'chronyd 服务', st.services.chronyd ? badge('运行中', '#2e7d32') : badge('未运行', '#c62828') ],
			[ '当前参考源', tr[1] ? (tr[1] == 'GPS' ? badge('GPS 卫星', '#2e7d32') : tr[1]) : '-' ],
			[ '层级 (Stratum)', tr[2] ?? '-' ],
			[ '本机与参考源偏差', tr[4] != null ? fmtOff(tr[4]) : '-' ],
			[ 'RMS 偏差', tr[6] != null ? fmtOff(tr[6]) : '-' ],
			[ '频率修正', tr[7] != null ? (+tr[7]).toFixed(3) + ' ppm' : '-' ],
			[ '闰秒状态', tr[13] || '-' ]
		]);

		const rows = (st.sources || []).map(r => {
			const s = STATE[r[1]] || [ r[1], '#757575' ];
			return [
				r[0] == '#' ? '本地时钟 (GPS)' : 'NTP 服务器',
				r[2], r[3], badge(s[0], s[1]),
				(+r[5]).toString(8),   /* chronyc -c prints reach in decimal; show the usual octal */
				(+r[6] > 1e9) ? '-' : r[6] + ' s', fmtOff(r[7]), '±' + fmtOff(r[9])
			];
		});

		return E('div', {}, [
			info,
			E('h4', {}, '时间源'),
			table([ '类型', '名称/地址', '层级', '状态', 'Reach', '上次接收', '偏差', '误差' ], rows, '无时间源')
		]);
	},

	renderClients: function(st) {
		const rows = (st.clients || []).filter(r => +r[1] > 0).map(r => [ r[0], r[1], r[2], r[5] + ' s 前' ]);
		return table([ '客户端地址', 'NTP 请求数', '丢弃数', '最近一次' ], rows, '暂无局域网设备来对时');
	},

	renderManage: function(st) {
		const conf = st.conf || {};
		const sug = gpsSuggestion(st);

		const modeSel = E('select', { 'class': 'cbi-input-select', 'id': 'gps-mode' },
			Object.keys(MODE_TXT).map(k => E('option', { 'value': k, 'selected': conf.mode == k ? '' : null }, MODE_TXT[k])));
		const offIn = E('input', { 'class': 'cbi-input-text', 'id': 'gps-offset', 'type': 'number', 'step': '0.001', 'value': (+conf.offset || 0).toFixed(4), 'style': 'width:10em' });

		const apply = E('button', { 'class': 'btn cbi-button cbi-button-apply', 'click': ui.createHandlerFn(this, function() {
			return callSetGps(modeSel.value, offIn.value).then(r => {
				if (r && r.error) ui.addNotification(null, E('p', {}, '保存失败: ' + r.error), 'danger');
				else ui.addNotification(null, E('p', {}, '已保存并重启 chronyd'), 'info');
			});
		}) }, '保存并应用');

		let sugEl;
		if (sug) {
			sugEl = E('div', { 'style': 'margin-top:8px' }, [
				E('span', {}, `GPS 相对网络时间偏差 ${fmtOff(sug.measured)}（样本 ${sug.samples}），建议偏移量 `),
				E('b', {}, sug.suggested.toFixed(4) + ' s'),
				' ',
				E('button', { 'class': 'btn cbi-button', 'click': function() {
					document.getElementById('gps-offset').value = sug.suggested.toFixed(4);
				} }, '填入建议值')
			]);
		}
		else {
			sugEl = E('div', { 'style': 'margin-top:8px' }, E('em', {},
				'校准提示：GPS 有数据且处于“仅监视”模式时，这里会根据网络时间自动计算建议偏移量。样本越多越准（建议运行 30 分钟以上）。'));
		}

		return E('div', {}, [
			kv([
				[ 'GPS 工作模式', modeSel ],
				[ 'NMEA 延迟补偿 (秒)', offIn ],
				[ '', apply ]
			]),
			sugEl,
			E('div', { 'style': 'margin-top:12px' }, [
				E('button', { 'class': 'btn cbi-button cbi-button-reset', 'click': ui.createHandlerFn(this, () => callRestart('gpsd')) }, '重启 gpsd'), ' ',
				E('button', { 'class': 'btn cbi-button cbi-button-reset', 'click': ui.createHandlerFn(this, () => callRestart('chronyd')) }, '重启 chronyd'), ' ',
				E('a', { 'class': 'btn cbi-button', 'href': L.url('admin/services/chrony') }, '上游 NTP 服务器设置 →')
			]),
			E('p', { 'style': 'margin-top:10px;color:#777' }, '说明：先用“仅监视”模式运行一段时间，填入建议偏移量后再切换到“主时间源”。当前配置行：' + (conf.line || '无'))
		]);
	},

	update: function(st) {
		dom.content(document.getElementById('sec-gps'), this.renderGps(st));
		dom.content(document.getElementById('sec-chrony'), this.renderChrony(st));
		dom.content(document.getElementById('sec-clients'), this.renderClients(st));
		document.getElementById('upd-time').textContent = new Date().toLocaleTimeString();
	},

	render: function(st) {
		const node = E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, 'GPS 授时服务器'),
			E('div', { 'class': 'cbi-map-descr' }, [ '局域网 NTP 地址：', E('b', {}, window.location.hostname), '　·　自动刷新，最后更新 ', E('span', { 'id': 'upd-time' }, '-') ]),
			E('div', { 'class': 'cbi-section' }, [ E('h3', {}, 'GPS 接收器'), E('div', { 'id': 'sec-gps' }) ]),
			E('div', { 'class': 'cbi-section' }, [ E('h3', {}, '授时同步状态'), E('div', { 'id': 'sec-chrony' }) ]),
			E('div', { 'class': 'cbi-section' }, [ E('h3', {}, '局域网客户端'), E('div', { 'id': 'sec-clients' }) ]),
			E('div', { 'class': 'cbi-section' }, [ E('h3', {}, '管理'), E('div', { 'id': 'sec-manage' }, this.renderManage(st)) ])
		]);

		requestAnimationFrame(() => this.update(st));
		poll.add(() => callStatus().then(s => this.update(s)), 5);
		return node;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
