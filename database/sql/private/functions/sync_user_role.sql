-- public.users.role is the source of truth for a user's EAE role, but paver and
-- Storage read it from the JWT's app_metadata.role, which Auth copies from
-- auth.users.raw_app_meta_data. A role change therefore has to reach that
-- column, or it never leaves the database. The other keys there are Auth's.
create or replace function private.sync_user_role()
  returns trigger
  language plpgsql
  security definer
  set search_path to 'public', 'rls', 'private', 'pg_catalog'
  AS $function$
declare
	target uuid;
	eae_role public.roles;
begin
	if tg_op = 'DELETE' then
		target = old.id;
		eae_role = 'guest';
	else
		target = new.id;
		eae_role = coalesce(new.role, 'guest');
	end if;

	update auth.users set raw_app_meta_data =
		jsonb_set(coalesce(raw_app_meta_data, '{}'::jsonb), '{role}', to_jsonb(eae_role))
		where id = target and raw_app_meta_data ->> 'role' is distinct from eae_role::text;

	return null;
end $function$;

revoke all on function "private"."sync_user_role"() from public;

grant execute on function "private"."sync_user_role"() to "anon", "authenticated", "service_role";
