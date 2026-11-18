-- File-store URLs written into datasets' text -- metadata fields such as
-- download_original_url and learn_more_url, prose, and its translations --
-- as copy jobs for `paver repave -move`, one per URL and country, under the
-- highest geography in that country that mentions it. A sentence's closing
-- punctuation is not part of the URL. :hosts is a regular expression for the
-- file stores' hosts:
--
--   psql -At -v hosts='amazonaws\.com' -f links.sql

with texts as (
	select d.id, d.geography_id, k.value::text as text
	from datasets d, jsonb_each(coalesce(d.metadata, '{}')) k
	union all
	select d.id, d.geography_id, v.text
	from datasets d, lateral (values
		(d.name_long_translations::text), (d.description_translations::text), (d.cautions_translations::text),
		(d.sources_translations::text), (d.license_translations::text), (d.suggested_citation_translations::text)
	) v(text)
	where v.text is not null
), urls as (
	select t.geography_id, rtrim(m[1], '.,;:') as url
	from texts t, regexp_matches(t.text, '(https?://[^/"[:space:]\\<>()]*' || :'hosts' || '/[^"[:space:]\\<>()]*)', 'g') m
)
select distinct on (u.url, t.path[1]) jsonb_build_object(
	'endpoint', u.url,
	'geography', u.geography_id,
	'root', t.path[1],
	'routine', 'copy',
	'column', 'text')
from urls u
join geographies_tree_up t on t.id = u.geography_id
order by u.url, t.path[1], cardinality(t.path), u.geography_id;
