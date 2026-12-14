-- Assertions for the users.role -> auth.users.raw_app_meta_data trigger, on a
-- throwaway database (role-sync-test.sh creates it). Every check raises on
-- failure; notices report the ones that passed.

create function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
	if not coalesce(ok, false) then
		raise exception 'role sync: %', what;
	end if;
	raise notice 'ok: %', what;
end $$;

create function pg_temp.meta(uid uuid) returns jsonb language sql stable as $$
	select raw_app_meta_data from auth.users where id = uid
$$;

create function pg_temp.role(uid uuid) returns text language sql stable as $$
	select raw_app_meta_data ->> 'role' from auth.users where id = uid
$$;

\o /dev/null

-- The actor is the root the other changes are made as; Auth's own keys on it
-- stand for the metadata the trigger must leave alone.
insert into auth.users (id, aud, role, email, raw_app_meta_data, raw_user_meta_data) values
	('00000000-0000-0000-0000-0000000000a0', 'authenticated', 'authenticated', 'actor@role-sync.test',
	 '{"provider":"email","providers":["email"]}', '{}');

-- Bootstrapping a first root has no one above it to ask, so it is done the way
-- the load script does, with triggers off; the same update with them on is the
-- one the trigger has to see.
set session_replication_role = replica;
update public.users set role = 'root' where id = '00000000-0000-0000-0000-0000000000a0';
set session_replication_role = origin;
update public.users set role = 'root' where id = '00000000-0000-0000-0000-0000000000a0';

select pg_temp.check(
	pg_temp.role('00000000-0000-0000-0000-0000000000a0') = 'root'
	and pg_temp.meta('00000000-0000-0000-0000-0000000000a0') -> 'providers' is not null,
	'the actor is root and keeps its Auth keys');

select set_config('request.jwt.claims',
	'{"sub":"00000000-0000-0000-0000-0000000000a0","role":"authenticated"}', false) \g /dev/null

-- A signup: Auth creates the Auth account, which brings the user in as guest.
insert into auth.users (id, aud, role, email, raw_app_meta_data, raw_user_meta_data) values
	('00000000-0000-0000-0000-0000000000b0', 'authenticated', 'authenticated', 'subject@role-sync.test',
	 '{"provider":"email","providers":["email"]}', '{"subscribe":true}');

select pg_temp.check(
	pg_temp.role('00000000-0000-0000-0000-0000000000b0') = 'guest'
	and pg_temp.meta('00000000-0000-0000-0000-0000000000b0') -> 'providers' = '["email"]'::jsonb,
	'a signup arrives in Auth as guest, other keys intact');

-- Promotion, the case that never left the database before.
update public.users set role = 'admin' where id = '00000000-0000-0000-0000-0000000000b0';

select pg_temp.check(
	pg_temp.role('00000000-0000-0000-0000-0000000000b0') = 'admin'
	and pg_temp.meta('00000000-0000-0000-0000-0000000000b0') -> 'provider' = '"email"'::jsonb,
	'a promotion reaches Auth and keeps the other keys');

-- The same role again is a no-op: Auth's row is not written.
create temp table before_xmin as
	select xmin as x from auth.users where id = '00000000-0000-0000-0000-0000000000b0';
update public.users set role = 'admin' where id = '00000000-0000-0000-0000-0000000000b0';

select pg_temp.check(
	(select xmin = (select x from before_xmin) from auth.users where id = '00000000-0000-0000-0000-0000000000b0'),
	'repeating a role does not write Auth again');

-- A change of something else is not a role change.
update public.users set about = '{"note":"x"}', email = 'subject2@role-sync.test'
	where id = '00000000-0000-0000-0000-0000000000b0';

select pg_temp.check(
	(select xmin = (select x from before_xmin) from auth.users where id = '00000000-0000-0000-0000-0000000000b0')
	and pg_temp.role('00000000-0000-0000-0000-0000000000b0') = 'admin',
	'an unrelated update leaves Auth alone');

-- A null role is the default one.
update public.users set role = null where id = '00000000-0000-0000-0000-0000000000b0';

select pg_temp.check(
	pg_temp.role('00000000-0000-0000-0000-0000000000b0') = 'guest',
	'a null role is guest');

-- Losing the row loses the role; the Auth account keeps its other keys.
update public.users set role = 'manager' where id = '00000000-0000-0000-0000-0000000000b0';
delete from public.users where id = '00000000-0000-0000-0000-0000000000b0';

select pg_temp.check(
	pg_temp.role('00000000-0000-0000-0000-0000000000b0') = 'guest'
	and pg_temp.meta('00000000-0000-0000-0000-0000000000b0') -> 'providers' = '["email"]'::jsonb,
	'a deleted user is demoted in Auth');

-- An Auth account with no metadata at all gets an object to put the role in.
update auth.users set raw_app_meta_data = null where id = '00000000-0000-0000-0000-0000000000b0';
insert into public.users (id, email, role) values
	('00000000-0000-0000-0000-0000000000b0', 'subject2@role-sync.test', 'manager');

select pg_temp.check(
	pg_temp.meta('00000000-0000-0000-0000-0000000000b0') = '{"role":"manager"}'::jsonb,
	'a user inserted with no Auth metadata gets one');

-- The role hierarchy still holds: the guard sits before the trigger, so a
-- refused change never reaches Auth.
insert into auth.users (id, aud, role, email) values
	('00000000-0000-0000-0000-0000000000c0', 'authenticated', 'authenticated', 'manager@role-sync.test');
update public.users set role = 'manager' where id = '00000000-0000-0000-0000-0000000000c0';
select set_config('request.jwt.claims',
	'{"sub":"00000000-0000-0000-0000-0000000000c0","role":"authenticated"}', false) \g /dev/null

do $$
declare
	n int;
begin
	update public.users set role = 'director' where id = '00000000-0000-0000-0000-0000000000b0';
	get diagnostics n = row_count;
	if n > 0 then
		raise exception 'role sync: a manager promoted someone to director';
	end if;
exception when others then
	if sqlerrm like 'role sync:%' then
		raise;
	end if;
	raise notice 'ok: a manager cannot promote above their own role (%)', sqlerrm;
end $$;

select pg_temp.check(
	pg_temp.role('00000000-0000-0000-0000-0000000000b0') = 'manager',
	'the refused promotion left Auth as it was');

-- A user may edit their own row (the self policy) but not their own role.
select set_config('request.jwt.claims',
	'{"sub":"00000000-0000-0000-0000-0000000000b0","role":"authenticated"}', false) \g /dev/null
set role authenticated;

do $$
declare
	n int;
begin
	update public.users set role = 'root' where id = '00000000-0000-0000-0000-0000000000b0';
	get diagnostics n = row_count;
	if n > 0 then
		raise exception 'role sync: a user promoted themselves to root';
	end if;
exception when others then
	if sqlerrm like 'role sync:%' then
		raise;
	end if;
	raise notice 'ok: a user cannot raise their own role (%)', sqlerrm;
end $$;

reset role;

select pg_temp.check(
	pg_temp.role('00000000-0000-0000-0000-0000000000b0') = 'manager',
	'Auth still says manager');
