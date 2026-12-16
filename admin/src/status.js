import pgrest from '../lib/pgrest.js';

import { t } from './i18n.js';

const _api =  new pgrest();
_api.base = dt.config.status;
_api.flash = dt.FLASH;

export const base = "tasks";

export const model = {
	"schema": {
		"id": {
			"type": "string",
		},
		"info": {
			"type": "string",
		},
		"status": {
			"type": "string",
		},
	},

	"parse": function(m) {
		switch (m['state']) {
		case 1:
			m['_failed'] = true;
			break;
		case 0:
			m['_running'] = true;
			break;
		case -1:
			m['_not_running'] = true;
			break;
		}

		const d = new Date(m['last-run']);

		m['last-run'] = t('admin.status.date_at', { "date": d.toLocaleDateString(), "time": d.toLocaleTimeString() });

		m['infos'] = m['info'] ? m['info'].join("\n") : "";

		return m;
	},
};

export const collection = {
	"endpoint": { "world": "eae" },
	"parse":    model.parse,
};

export const header = t('admin.status.header');

export const new_disabled = true;

export const api = _api;
