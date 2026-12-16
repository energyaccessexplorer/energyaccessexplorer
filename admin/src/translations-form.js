function clone(value) {
	if (Array.isArray(value)) return value.map(clone);
	if (value && typeof value === 'object')
		return Object.fromEntries(Object.entries(value).map(([k,v]) => [k, clone(v)]));

	return value;
}

function get(object, path) {
	return path.split('.').reduce((value,key) => value?.[key], object);
}

function set(object, path, value) {
	const keys = path.split('.');
	const last = keys.pop();
	const parent = keys.reduce((object,key) => object[key] ||= {}, object);
	parent[last] = value;
}

function present(value) {
	return typeof value === 'string' ? value.trim() !== '' : value !== null && value !== undefined;
}

// jsonb reorders object keys, so stored rows and forms only agree on values.
export function same(a,b) {
	if (a === b) return true;
	if (!a || !b || typeof a !== 'object' || typeof b !== 'object') return false;
	if (Array.isArray(a) !== Array.isArray(b)) return false;

	const keys = Object.keys(a);
	if (keys.length !== Object.keys(b).length) return false;

	return keys.every(key => Object.hasOwn(b, key) && same(a[key], b[key]));
}

export function translation_columns(model) {
	return [...new Set(Object.values(model.translations || {}))];
}

export function english_source(model, row, path) {
	if (model.base === 'datasets' && path === 'name_long') {
		if (present(row.name_long)) return row.name_long;
		if (present(row.name)) return row.name;
		return row.category?.name_long || '';
	}

	return get(row,path) || '';
}

// The tool shows the category's translation when a dataset has none of its own.
function inherited_category_translation(row, locale) {
	return row.category?.name_long_translations?.[locale] || '';
}

function project_path_labels(controls, locale) {
	if (!controls || !Array.isArray(controls.path)) return controls;

	const stored = Array.isArray(controls.path_translations) ? controls.path_translations : [];
	controls.path_translations = controls.path.map((slug,index) => ({
		"slug":          slug,
		"original_slug": slug,
		"label":         stored[index]?.[locale] || '',
		"source":        stored[index]?.en || '',
	}));

	return controls;
}

export function project(model, row, locale) {
	const data = clone(row);

	for (const [path,column] of Object.entries(model.translations || {})) {
		if (locale === 'en') continue;

		set(data, path, row[column]?.[locale] || '');
	}

	if (model.path_translations) {
		const controls = get(data, model.path_translations.path.split('.').slice(0,-1).join('.'));
		if (controls) project_path_labels(controls, locale);
	}

	return data;
}

export function project_schema(model, schema, row, locale) {
	const projected = clone(schema);
	const path_spec = model.path_translations;

	function visit(field, path) {
		if (!field || typeof field !== 'object') return;

		if (path_spec && path === path_spec.translations) {
			field.translation_aligned = true;
			field.aligned_with = path_spec.path.split('.').pop();
			field.sortable = false;
		}

		if (locale !== 'en') {
			const source = path_spec && path === `${path_spec.translations}.label` ?
				data => data.source : english_source(model, row, path);

			if (model.translations?.[path] || (path_spec && path === `${path_spec.translations}.label`)) {
				const inherited = model.base === 'datasets' && path === 'name_long' ?
					inherited_category_translation(row, locale) : '';

				field.translation = { locale, source, "placeholder": inherited || undefined };
				field.required = false;
			}
			else field.translation_readonly = true;
		}

		if (field.type === 'object') {
			for (const [key,child] of Object.entries(field.schema || {}))
				visit(child, path ? `${path}.${key}` : key);
		}
		else if (field.type === 'array') visit(field.schema, path);
	}

	for (const [key,field] of Object.entries(projected)) visit(field, key);

	return projected;
}

function preserve_object(stored, parsed, schema) {
	if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return clone(parsed);

	const result = {};

	for (const [key,value] of Object.entries(stored || {}))
		if (!schema?.[key]) result[key] = clone(value);

	for (const [key,value] of Object.entries(parsed))
		result[key] = preserve_value(stored?.[key], value, schema?.[key]);

	return result;
}

function preserve_value(stored, parsed, field) {
	if (!field) return clone(parsed);

	if (field.type === 'object') return preserve_object(stored, parsed, field.schema);

	if (field.type === 'array' && Array.isArray(parsed)) {
		const element = field.schema;
		return parsed.map((value,index) => {
			if (element?.type === 'object')
				return preserve_object(stored?.[index], value, element.schema);
			return clone(value);
		});
	}

	return clone(parsed);
}

function merge_locale(stored, locale, value) {
	const result = stored && typeof stored === 'object' && !Array.isArray(stored) ? clone(stored) : {};

	if (present(value)) result[locale] = value;
	else delete result[locale];

	return Object.keys(result).length ? result : null;
}

function merge_path_label(stored, locale, value) {
	const result = stored && typeof stored === 'object' && !Array.isArray(stored) ? clone(stored) : {};

	if (present(value)) result[locale] = value;
	else delete result[locale];

	return result;
}

export function fold_path_translations(stored_controls, parsed_controls, locale) {
	if (!parsed_controls || !Array.isArray(parsed_controls.path)) return undefined;

	const had_storage = Array.isArray(stored_controls?.path_translations);
	const stored = had_storage ? clone(stored_controls.path_translations) : [];
	const labels = Array.isArray(parsed_controls.path_translations) ? parsed_controls.path_translations : [];

	if (locale === 'en') {
		const previous_path = Array.isArray(stored_controls?.path) ? stored_controls.path : [];
		const used = new Set();

		return parsed_controls.path.map((_,index) => {
			const original = labels[index]?.original_slug ?? labels[index]?.slug;
			const stored_index = previous_path.findIndex((slug,index) => slug === original && !used.has(index));
			if (stored_index !== -1) used.add(stored_index);

			return merge_path_label(stored[stored_index], 'en', labels[index]?.label);
		});
	}

	const result = stored;
	const path = Array.isArray(stored_controls?.path) ? stored_controls.path : parsed_controls.path;
	for (let index = 0; index < path.length; index++) {
		const value = labels[index]?.label;
		if (index < result.length || present(value) || stored[index]?.[locale] !== undefined)
			result[index] = merge_path_label(stored[index], locale, value);
	}

	for (let index = 0; index < result.length; index++) result[index] ??= {};

	if (!had_storage && result.length === 0) return undefined;
	return result;
}

export function fold(model, stored_row, parsed_form, locale) {
	const result = locale === 'en' ?
		preserve_object(stored_row, parsed_form, model.schema) : clone(stored_row);

	for (const [path,column] of Object.entries(model.translations || {})) {
		if (locale === 'en') {
			if (stored_row[column] === undefined) delete result[column];
			else result[column] = clone(stored_row[column]);
		}
		else result[column] = merge_locale(stored_row[column], locale, get(parsed_form, path));
	}

	if (model.path_translations) {
		const parent_path = model.path_translations.path.split('.').slice(0,-1).join('.');
		const stored_controls = get(stored_row, parent_path);
		const parsed_controls = get(parsed_form, parent_path);
		const folded = fold_path_translations(stored_controls, parsed_controls, locale);

		if (folded !== undefined) {
			if (!get(result, parent_path)) set(result, parent_path, clone(stored_controls || parsed_controls || {}));
			set(result, model.path_translations.translations, folded);
		}
	}

	return result;
}

export function translation_changes(model, stored_row, folded) {
	const changes = {};

	for (const column of translation_columns(model)) {
		if (!(column in folded)) continue;
		if (!same(stored_row[column], folded[column])) changes[column] = folded[column];
	}

	return changes;
}

function aligned_index(path, previous_path, used) {
	return previous_path.findIndex((previous,index) => previous === path && !used.has(index));
}

export function align_path_entries(path, previous_path, entries) {
	const used = new Set();

	return path.map(slug => {
		const index = aligned_index(slug, previous_path, used);
		if (index === -1) return { "label": "", "original_slug": null };

		used.add(index);
		return entries[index];
	});
}

export function align_path_labels(path, previous_path, labels) {
	const used = new Set();

	return path.map(slug => {
		const index = aligned_index(slug, previous_path, used);
		if (index === -1) return '';

		used.add(index);
		return labels[index] || '';
	});
}
