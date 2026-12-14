-- pg-delta schema apply --dry-run
-- Execute statements one at a time, in order, on one database session.
-- Stop on the first error and preserve autocommit outside BEGIN/COMMIT blocks.
-- Do not submit this as one multi-statement request or wrap it in one transaction.

BEGIN;
SET LOCAL search_path = pg_catalog;
SET LOCAL check_function_bodies = off;
CREATE OR REPLACE FUNCTION private.sync_user_role()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'rls', 'private', 'pg_catalog'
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
CREATE TRIGGER role_sync AFTER INSERT OR DELETE OR UPDATE OF role ON public.users FOR EACH ROW EXECUTE FUNCTION private.sync_user_role();
REVOKE ALL ON FUNCTION "private"."sync_user_role"() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION "private"."sync_user_role"() TO "anon", "authenticated", "service_role";
COMMIT;
