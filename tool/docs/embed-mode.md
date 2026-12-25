# Embedding the analysis screen

Another site can show the analysis screen in an iframe:

```html
<iframe src="https://www.energyaccessexplorer.org/tool/a/?id=<geography id>&embed=1"></iframe>
```

With `embed=1` the page has no navigation bar, cookie notice, analytics, Hotjar
or Sentry, its panels start closed, and it runs at any width instead of asking
for a larger screen.

## URL parameters

These work with or without `embed=1`. An invalid value is ignored.

| Parameter | Value | Effect |
| --- | --- | --- |
| `id` | geography id | Required. |
| `inputs` | comma-separated layers | Turns layers on, each by id or by its dataset's or category's name, in any case. |
| `lng`, `lat` | degrees | Centers the map. Both are needed. |
| `zoom` | 0 to 20 | Sets the zoom. |
| `divtier`, `subdiv` | tier and division id | Selects a division and fits the map to it, as "Change Geography" does. `lng`, `lat` and `zoom` apply on top. |
| `criteria` | `1` or `0` | Shows only the areas that meet all the criteria. |

## Messages

The page and the site around it talk with `window.postMessage`. Only the sites
in the `EMBED_ORIGINS` setting (`tool.embed_origins` in an environment file),
as comma-separated origins, are sent or listened to. While it is empty the
iframe shows but trades no messages.

### From the tool

`eae:ready`, once the geography has loaded and in answer to every `eae:ping`.
`divisions` lists every division of each tier:

```js
{
  type: "eae:ready",
  divisions: [{ tier: 1, name: "Subcounty", entries: [{ id: 0, name: "Kaiti" }] }],
}
```

`eae:view`, half a second after the map stops moving:

```js
{ type: "eae:view", zoom: 8.36, center: { lng: 94.3077, lat: 26.107 } }
```

### To the tool

`eae:ping` asks for `eae:ready`, for a page that started listening too late.

`eae:set` changes any of the following. Fields that are missing or invalid
leave things as they are:

```js
{
  type: "eae:set",
  divtier: 1,
  subdiv: 4,
  zoom: 8,
  center: { lng: 94.3, lat: 26.1 },
  bounds: [93.3, 25.2, 95.2, 27.0], // west, south, east, north
  criteria: true,
  layers: { on: ["population-density"], off: ["ghi"] }, // by exact id or name
}
```

The map goes to the division first, then to `center` and `zoom`, then to
`bounds`. The outline and the divisions are not layers and cannot be turned off.
