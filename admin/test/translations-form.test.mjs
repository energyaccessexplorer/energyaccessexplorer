import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
	align_path_entries,
	align_path_labels,
	english_source,
	fold,
	fold_path_translations,
	project,
	project_schema,
	same,
	translation_changes,
	translation_columns,
} from '../src/translations-form.js';

const dataset_model = {
	"base": "datasets",
	"translations": {
		"name_long":                   "name_long_translations",
		"metadata.description":        "description_translations",
		"metadata.cautions":           "cautions_translations",
		"metadata.license":            "license_translations",
		"metadata.sources":            "sources_translations",
		"metadata.suggested_citation": "suggested_citation_translations",
	},
	"schema": {
		"name":      { "type": "string" },
		"name_long": { "type": "string", "required": true },
		"deployment": {
			"type":   "array",
			"schema": { "type": "string" },
		},
		"metadata": {
			"type":   "object",
			"schema": {
				"description":        { "type": "text", "required": true },
				"cautions":           { "type": "text" },
				"license":            { "type": "text" },
				"sources":            { "type": "text" },
				"suggested_citation": { "type": "text" },
				"content_date":       { "type": "string" },
			},
		},
	},
};

const category_model = {
	"translations": {
		"name_long":   "name_long_translations",
		"description": "description_translations",
	},
	"path_translations": {
		"path":         "controls.path",
		"translations": "controls.path_translations",
	},
	"schema": {
		"name_long":   { "type": "string", "required": true },
		"description": { "type": "text" },
		"unit":        { "type": "string" },
		"controls":    {
			"type":   "object",
			"schema": {
				"range": { "type": "string" },
				"path":  {
					"type":   "array",
					"schema": { "type": "string" },
				},
				"path_translations": {
					"type":   "array",
					"schema": {
						"type":   "object",
						"schema": {
							"slug":          { "type": "hidden" },
							"original_slug": { "type": "hidden" },
							"label":         { "type": "string" },
						},
					},
				},
			},
		},
	},
};

function dataset_row() {
	return {
		"id":       "dataset-1",
		"name":     "dataset-name",
		"name_long": "English name",
		"deployment": ["public"],
		"metadata": {
			"description":        "English description",
			"cautions":           "English cautions",
			"license":            "English license",
			"sources":            "English sources",
			"suggested_citation": "English citation",
			"content_date":       "2024",
			"unknown_setting":    { "keep": true },
		},
		"name_long_translations":           { "fr": "Nom", "zh": "名称" },
		"description_translations":         { "fr": "Description", "zh": "描述" },
		"cautions_translations":            { "fr": "Avertissements" },
		"license_translations":             { "zh": "许可" },
		"sources_translations":             null,
		"suggested_citation_translations": { "fr": "Citation", "zh": "引用" },
	};
}

function category_row() {
	return {
		"id":          "category-1",
		"name_long":   "Energy access",
		"description": "English category description",
		"unit":        "kWh",
		"controls":    {
			"range":             "double",
			"unknown_control":   { "keep": true },
			"path":              ["demand", "household"],
			"path_translations": [
				{ "en": "Demand", "fr": "Demande", "zh": "需求" },
				{ "en": "Household", "fr": "Ménage" },
			],
		},
		"name_long_translations":   { "fr": "Accès à l'énergie" },
		"description_translations": { "zh": "类别描述" },
	};
}

test('translation columns are unique storage columns', () => {
	assert.deepEqual(translation_columns(dataset_model), [
		'name_long_translations',
		'description_translations',
		'cautions_translations',
		'license_translations',
		'sources_translations',
		'suggested_citation_translations',
	]);
});

test('project renders every dataset translation and blanks missing values', () => {
	const row = dataset_row();
	const projected = project(dataset_model, row, 'fr');

	assert.equal(projected.name_long, 'Nom');
	assert.equal(projected.metadata.description, 'Description');
	assert.equal(projected.metadata.cautions, 'Avertissements');
	assert.equal(projected.metadata.license, '');
	assert.equal(projected.metadata.sources, '');
	assert.equal(projected.metadata.suggested_citation, 'Citation');
	assert.equal(projected.metadata.content_date, '2024');
	assert.equal(row.metadata.license, 'English license');
});

test('a blank dataset name offers the inherited category translation only as a placeholder', () => {
	const row = dataset_row();
	row.name = '';
	row.name_long = '';
	row.name_long_translations = null;
	row.category = {
		"name_long":              "Crops",
		"name_long_translations": { "fr": "Cultures", "zh": "作物" },
	};

	assert.equal(english_source(dataset_model, row, 'name_long'), 'Crops');
	assert.equal(project(dataset_model, row, 'fr').name_long, '');
	assert.equal(project(dataset_model, row, 'zh').name_long, '');
	assert.equal(project_schema(dataset_model, dataset_model.schema, row, 'fr').name_long.translation.placeholder, 'Cultures');
	assert.equal(fold(dataset_model, row, project(dataset_model, row, 'fr'), 'fr').name_long_translations, null);

	row.name = 'dataset-name';
	row.name_long = 'Crop yields';
	assert.equal(english_source(dataset_model, row, 'name_long'), 'Crop yields');
	assert.equal(project(dataset_model, row, 'fr').name_long, '');
	assert.equal(project_schema(dataset_model, dataset_model.schema, row, 'fr').name_long.translation.placeholder, 'Cultures');

	row.name_long_translations = { "fr": "Rendements" };
	assert.equal(project(dataset_model, row, 'fr').name_long, 'Rendements');
});

test('project_schema disables structural fields and relaxes translated requirements', () => {
	const row = dataset_row();
	const schema = project_schema(dataset_model, dataset_model.schema, row, 'fr');

	assert.equal(schema.name_long.translation.source, 'English name');
	assert.equal(schema.name_long.required, false);
	assert.equal(schema.metadata.schema.description.required, false);
	assert.equal(schema.metadata.schema.description.translation.source, 'English description');
	assert.equal(schema.metadata.schema.content_date.translation_readonly, true);
	assert.equal(schema.deployment.translation_readonly, true);
	assert.equal(dataset_model.schema.name_long.required, true);
});

test('fold merges all dataset fields without changing English or structural data', () => {
	for (const locale of ['fr','zh']) {
		const row = dataset_row();
		const parsed = project(dataset_model, row, locale);
		parsed.name_long = `new ${locale} name`;
		parsed.metadata.description = `new ${locale} description`;
		parsed.metadata.cautions = `new ${locale} cautions`;
		parsed.metadata.license = `new ${locale} license`;
		parsed.metadata.sources = `new ${locale} sources`;
		parsed.metadata.suggested_citation = `new ${locale} citation`;
		parsed.metadata.content_date = '1999';
		parsed.deployment = [];

		const folded = fold(dataset_model, row, parsed, locale);
		assert.equal(folded.name_long, row.name_long);
		assert.deepEqual(folded.metadata, row.metadata);
		assert.deepEqual(folded.deployment, row.deployment);

		for (const [path,column] of Object.entries(dataset_model.translations))
			assert.equal(folded[column][locale], get_test_path(parsed, path));

		assert.deepEqual(Object.keys(translation_changes(dataset_model, row, folded)), translation_columns(dataset_model));
	}
});

function get_test_path(object, path) {
	return path.split('.').reduce((value,key) => value[key], object);
}

test('blank translations delete only their locale and empty objects become null', () => {
	const row = dataset_row();
	const parsed = project(dataset_model, row, 'fr');
	parsed.name_long = '   ';
	parsed.metadata.cautions = '';
	parsed.metadata.sources = '';

	const folded = fold(dataset_model, row, parsed, 'fr');
	assert.deepEqual(folded.name_long_translations, { "zh": "名称" });
	assert.equal(folded.cautions_translations, null);
	assert.equal(folded.sources_translations, null);
	assert.deepEqual(folded.description_translations, row.description_translations);
	assert.deepEqual(Object.keys(translation_changes(dataset_model, row, folded)), [
		'name_long_translations',
		'cautions_translations',
	]);
});

test('English folds edits while translation columns stay byte-identical', () => {
	const row = dataset_row();
	const parsed = project(dataset_model, row, 'en');
	parsed.name_long = 'Changed English name';
	parsed.metadata.description = 'Changed English description';
	delete parsed.metadata.unknown_setting;

	const folded = fold(dataset_model, row, parsed, 'en');
	assert.equal(folded.name_long, 'Changed English name');
	assert.equal(folded.metadata.description, 'Changed English description');
	assert.deepEqual(folded.metadata.unknown_setting, { "keep": true });
	assert.deepEqual(folded.deployment, row.deployment);
	assert.deepEqual(translation_changes(dataset_model, row, folded), {});
});

test('category projection and folding cover name, description, and other locales', () => {
	const row = category_row();
	const parsed = project(category_model, row, 'fr');
	assert.equal(parsed.name_long, "Accès à l'énergie");
	assert.equal(parsed.description, '');

	parsed.name_long = 'Nouveau nom';
	parsed.description = 'Nouvelle description';
	parsed.unit = 'disabled edit';
	const folded = fold(category_model, row, parsed, 'fr');

	assert.equal(folded.name_long, row.name_long);
	assert.equal(folded.description, row.description);
	assert.equal(folded.unit, row.unit);
	assert.deepEqual(folded.name_long_translations, {
		"fr": "Nouveau nom",
	});
	assert.deepEqual(folded.description_translations, {
		"fr": "Nouvelle description",
		"zh": "类别描述",
	});
});

test('path labels project by index and normalise missing, short, and long storage', () => {
	const row = category_row();
	row.controls.path = ['one', 'two', 'three'];
	row.controls.path_translations = [
		{ "en": "One", "fr": "Un" },
		{ "en": "Two", "fr": "Deux" },
		{ "en": "Three", "fr": "Trois" },
		{ "en": "Extra", "fr": "Supplémentaire" },
	];

	const projected = project(category_model, row, 'fr').controls.path_translations;
	assert.deepEqual(projected, [
		{ "slug": "one", "original_slug": "one", "label": "Un", "source": "One" },
		{ "slug": "two", "original_slug": "two", "label": "Deux", "source": "Two" },
		{ "slug": "three", "original_slug": "three", "label": "Trois", "source": "Three" },
	]);

	row.controls.path_translations = [{ "en": "One" }];
	assert.deepEqual(project(category_model, row, 'zh').controls.path_translations, [
		{ "slug": "one", "original_slug": "one", "label": "", "source": "One" },
		{ "slug": "two", "original_slug": "two", "label": "", "source": "" },
		{ "slug": "three", "original_slug": "three", "label": "", "source": "" },
	]);
});

test('English path folding preserves other locales and drops blank English labels', () => {
	const stored = category_row().controls;
	const parsed = project(category_model, { "controls": stored }, 'en').controls;
	parsed.path_translations[0].label = '';
	parsed.path_translations[1].label = 'Households';

	const folded = fold_path_translations(stored, parsed, 'en');
	assert.deepEqual(folded, [
		{ "fr": "Demande", "zh": "需求" },
		{ "en": "Households", "fr": "Ménage" },
	]);
});

test('non-English path folding changes only the active locale and preserves controls', () => {
	const row = category_row();
	const parsed = project(category_model, row, 'zh').controls;
	parsed.path_translations[0].label = '新的需求';
	parsed.path_translations[1].label = '';
	parsed.path = [];
	parsed.range = 'none';
	parsed.unknown_control = null;

	const folded = fold(category_model, row, { "controls": parsed }, 'zh');
	assert.deepEqual(folded.controls.path, row.controls.path);
	assert.equal(folded.controls.range, 'double');
	assert.deepEqual(folded.controls.unknown_control, { "keep": true });
	assert.deepEqual(folded.controls.path_translations, [
		{ "en": "Demand", "fr": "Demande", "zh": "新的需求" },
		{ "en": "Household", "fr": "Ménage" },
	]);
});

test('blank path edits do not introduce storage in a non-English save', () => {
	const stored = {
		"range": "double",
		"path":  ["one", "two"],
	};
	const parsed = {
		"range": "none",
		"path":  [],
		"path_translations": [
			{ "slug": "one", "label": "" },
			{ "slug": "two", "label": "" },
		],
	};

	assert.equal(fold_path_translations(stored, parsed, 'fr'), undefined);
});

test('path alignment handles insertion, removal, and reordering', () => {
	const labels = ['One', 'Two', 'Three'];
	const previous = ['one', 'two', 'three'];

	assert.deepEqual(align_path_labels(['new','one','two','three'], previous, labels), ['', 'One', 'Two', 'Three']);
	assert.deepEqual(align_path_labels(['one','three'], previous, labels), ['One', 'Three']);
	assert.deepEqual(align_path_labels(['three','one','two'], previous, labels), ['Three', 'One', 'Two']);

	const entries = labels.map((label,index) => ({
		"label":         label,
		"original_slug": previous[index],
		"source":        `English ${label}`,
	}));
	assert.deepEqual(align_path_entries(['three','new','one'], previous, entries), [
		entries[2],
		{ "label": "", "original_slug": null },
		entries[0],
	]);
});

test('English category fold normalises labels and preserves unknown controls keys', () => {
	const row = category_row();
	row.controls.path_translations = [{ "en": "Demand", "fr": "Demande" }];
	const parsed = project(category_model, row, 'en');
	parsed.controls.path = ['household', 'demand', 'new-slug'];
	parsed.controls.path_translations = [
		{ "slug": "household", "label": "Household" },
		{ "slug": "demand", "label": "Demand" },
		{ "slug": "new-slug", "label": "New" },
	];

	const folded = fold(category_model, row, parsed, 'en');
	assert.deepEqual(folded.controls.unknown_control, { "keep": true });
	assert.deepEqual(folded.controls.path_translations, [
		{ "en": "Household" },
		{ "en": "Demand", "fr": "Demande" },
		{ "en": "New" },
	]);
	assert.deepEqual(translation_changes(category_model, row, folded), {});
});

test('an untouched English form folds back to the stored controls, in whatever key order', () => {
	const row = category_row();
	row.controls = {
		"path":              ["demand", "household"],
		"range":             "double",
		"unknown_control":   { "keep": true },
		"path_translations": row.controls.path_translations,
	};

	const shown = project(category_model, row, 'en').controls;
	const parsed = {
		"controls": {
			"range":             shown.range,
			"path":              shown.path,
			"path_translations": shown.path_translations,
		},
	};
	const folded = fold(category_model, row, parsed, 'en').controls;

	assert.notEqual(JSON.stringify(folded), JSON.stringify(row.controls));
	assert.ok(same(folded, row.controls));
});

test('same compares values, not key order', () => {
	assert.ok(same({ "a": 1, "b": [1, { "c": null }] }, { "b": [1, { "c": null }], "a": 1 }));
	assert.ok(!same({ "a": 1 }, { "a": 1, "b": undefined }));
	assert.ok(!same([1, 2], [2, 1]));
	assert.ok(!same({ "0": 1 }, [1]));
	assert.ok(!same(null, {}));
});

test('a label beyond the stored path labels leaves no gaps', () => {
	const stored = { "path": ["demand", "household", "cooking"], "path_translations": [{ "en": "Demand" }] };
	const parsed = {
		"path":              stored.path,
		"path_translations": [{ "label": "" }, { "label": "" }, { "label": "Cuisson" }],
	};

	const folded = fold_path_translations(stored, parsed, 'fr');

	assert.deepEqual(folded, [{ "en": "Demand" }, {}, { "fr": "Cuisson" }]);
	assert.equal(JSON.stringify(folded).includes('null'), false);
});
