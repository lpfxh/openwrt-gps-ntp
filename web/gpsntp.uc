#!/usr/bin/env ucode
// rpcd backend for the "GPS 授时" LuCI page
'use strict';

import { popen, readfile, writefile } from 'fs';

const CONF = '/etc/chrony/chrony.conf';
const REFCLOCK_RE = /^refclock SHM 0/;

function run(cmd) {
	let p = popen(cmd, 'r');
	if (!p)
		return '';
	let out = p.read('all');
	p.close();
	return out ?? '';
}

function csv(cmd) {
	let rows = [];
	for (let l in split(trim(run(cmd)), '\n'))
		if (length(l))
			push(rows, split(l, ','));
	return rows;
}

function gps_conf() {
	for (let l in split(readfile(CONF) ?? '', '\n')) {
		if (!match(l, REFCLOCK_RE))
			continue;
		let m = match(l, /offset (-?[0-9.]+)/);
		return {
			present: true,
			line: l,
			offset: m ? +m[1] : 0,
			mode: match(l, /noselect/) ? 'noselect' : (match(l, /prefer/) ? 'prefer' : 'normal')
		};
	}
	return { present: false, offset: 0, mode: 'none' };
}

function gpsd_read() {
	let out = run(`(echo '?WATCH={"enable":true,"json":true}'; sleep 2) | nc 127.0.0.1 2947 2>/dev/null`);
	let res = { connected: false, devices: [], tpv: null, sky: null };
	for (let l in split(out, '\n')) {
		l = trim(l);
		if (!length(l))
			continue;
		let o;
		try { o = json(l); } catch (e) { continue; }
		if (type(o) != 'object')
			continue;
		res.connected = true;
		if (o.class == 'DEVICES')
			res.devices = o.devices ?? [];
		else if (o.class == 'TPV')
			res.tpv = o;
		else if (o.class == 'SKY' && o.satellites)
			res.sky = o;
		else if (o.class == 'SKY' && !res.sky)
			res.sky = o;
	}
	return res;
}

function running(name) {
	return length(trim(run(`pidof ${name}`))) > 0;
}

const methods = {
	status: {
		call: function() {
			return {
				now: time(),
				services: { gpsd: running('gpsd'), chronyd: running('chronyd') },
				conf: gps_conf(),
				gps: gpsd_read(),
				tracking: csv('chronyc -c tracking 2>/dev/null')[0] ?? [],
				sources: csv('chronyc -c -n sources 2>/dev/null'),
				stats: csv('chronyc -c -n sourcestats 2>/dev/null'),
				clients: csv('chronyc -c -n clients 2>/dev/null')
			};
		}
	},

	set_gps: {
		args: { mode: 'mode', offset: 'offset' },
		call: function(req) {
			let mode = req.args?.mode;
			let off = +(req.args?.offset ?? 0);
			if (!(mode in ['prefer', 'normal', 'noselect']))
				return { error: 'invalid mode' };
			if (off != off || off < -2 || off > 2)
				return { error: 'offset must be between -2 and 2 seconds' };

			let line = sprintf('refclock SHM 0:perm=0666 refid GPS precision 1e-1 offset %.4f delay 0.2 poll 3', off);
			if (mode == 'prefer')
				line += ' trust prefer';
			else if (mode == 'noselect')
				line += ' noselect';

			let lines = split(readfile(CONF) ?? '', '\n');
			let found = false;
			for (let i = 0; i < length(lines); i++) {
				if (match(lines[i], REFCLOCK_RE)) {
					lines[i] = line;
					found = true;
				}
			}
			if (!found)
				push(lines, line);
			writefile(CONF, join('\n', lines));
			system('/etc/init.d/chronyd restart >/dev/null 2>&1');
			return { result: 'ok', line: line };
		}
	},

	restart: {
		args: { service: 'service' },
		call: function(req) {
			let s = req.args?.service;
			if (!(s in ['gpsd', 'chronyd']))
				return { error: 'invalid service' };
			system(`/etc/init.d/${s} restart >/dev/null 2>&1`);
			return { result: 'ok' };
		}
	}
};

return { 'luci.gpsntp': methods };
