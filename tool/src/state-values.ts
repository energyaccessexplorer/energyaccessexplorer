// What STATE accepts, whether a value comes from the UI, the page's URL or a
// page embedding the tool. Pure: no DOM and no app globals.

const TABS = ['controls', 'cards', 'vectors', 'analysis', 'geographies', 'locations', 'points', 'config'];
const INDEXES = ['eai', 'ani', 'demand', 'supply'];
const VIEWS = ['data', 'filtered', 'analysis'];

export interface LngLat {
	readonly lng: number;
	readonly lat: number;
}

function number_within(v: unknown, min: number, max: number): number | undefined {
	if (typeof v !== 'number' && typeof v !== 'string') return undefined;
	if (typeof v === 'string' && !v.trim()) return undefined;

	const n = Number(v);
	return Number.isFinite(n) && n >= min && n <= max ? n : undefined;
}

function integer_within(v: unknown, min: number, max: number): number | undefined {
	const n = number_within(v, min, max);
	return Number.isInteger(n) ? n : undefined;
}

function one_of(v: unknown, values: readonly string[]): string | undefined {
	return values.find(x => x === v);
}

function lng_lat(v: unknown): LngLat | undefined {
	if (typeof v !== 'object' || v === null) return undefined;

	const c = v as { readonly lng?: unknown; readonly lat?: unknown };
	const lng = number_within(c.lng, -180, 180);
	const lat = number_within(c.lat, -90, 90);

	return lng === undefined || lat === undefined ? undefined : { lng, lat };
}

/** The value to store for attribute `p`, or undefined to refuse `v`. */
export function state_value(p: string, v: unknown): unknown {
	switch (p) {
	case 'tab':
		return one_of(v, TABS);

	case 'index':
		return one_of(v, INDEXES);

	case 'view':
		return one_of(v, VIEWS);

	case 'subdiv':
		return integer_within(v, 0, Infinity);

	case 'divtier':
		return integer_within(v, 0, 9);

	case 'variant':
		return v === 'raster' ? v : integer_within(v, 1, 9);

	case 'zoom':
		return number_within(v, 0, 20);

	case 'center':
		return lng_lat(v);

	case 'timeline':
		// null is a timeline geography without a selected date.
		return v === undefined || Number.isNaN(new Date(v as string).getTime()) ? undefined : v;

	default:
		throw new Error(`Unknown attribute '${p}'`);
	}
}

/** A [west, south, east, north] box the map can fit. */
export function is_bounds(v: unknown): v is readonly [number, number, number, number] {
	if (!Array.isArray(v) || v.length !== 4 || !v.every(Number.isFinite)) return false;

	const [west, south, east, north] = v as [number, number, number, number];
	return west >= -180 && east <= 180 && south >= -90 && north <= 90 && west < east && south < north;
}

/** Where to put the map: a division to fit, then a center and zoom over it. */
export interface Camera {
	readonly zoom?: number;
	readonly center?: LngLat;
	readonly divtier?: number;
	readonly subdiv?: number;
}

/** The camera attributes `source` has valid values for. */
export function camera(source: Readonly<Record<string, unknown>>): Camera {
	const valid = ['divtier', 'subdiv', 'zoom', 'center']
		.map(p => [p, state_value(p, source[p])])
		.filter(([, v]) => v !== undefined);

	return Object.fromEntries(valid) as Camera;
}

/** Whether the camera says enough to place the map by itself. */
export function places_map(c: Camera): boolean {
	return c.zoom !== undefined || c.center !== undefined || (c.divtier !== undefined && c.subdiv !== undefined);
}

export interface UrlView {
	readonly camera: Camera;
	readonly criteria?: boolean;
}

/** What a link to the analysis screen asks for (docs/embed-mode.md). */
export function url_view(params: URLSearchParams): UrlView {
	const criteria = params.get('criteria');

	return {
		"camera": camera({
			"zoom":    params.get('zoom'),
			"center":  { "lng": params.get('lng'), "lat": params.get('lat') },
			"divtier": params.get('divtier'),
			"subdiv":  params.get('subdiv'),
		}),
		...(criteria === null ? {} : { "criteria": ['1', 'true'].includes(criteria) }),
	};
}
