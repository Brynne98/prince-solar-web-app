-- Disposable local database only. Roll back the fixtures and the deliberately
-- inconsistent RPC answers used below to exercise otherwise unreachable races.
begin;
set local plpgsql.check_asserts = on;
do $$
declare
  u uuid := gen_random_uuid();
  a uuid; l uuid; ids bigint[]; r jsonb;
begin
  assert public.api_meta()='{"api":1,"min_app":"0.1.0","native_startup":1}'::jsonb;
  assert has_function_privilege('authenticated','public.api_native_startup()','execute');
  assert not has_function_privilege('anon','public.api_native_startup()','execute');
  assert not has_function_privilege('service_role','public.api_native_startup()','execute');
  assert has_function_privilege('anon','public.api_meta()','execute');
  assert has_function_privilege('authenticated','public.api_meta()','execute');
  assert (select provolatile='v' and not prosecdef from pg_proc where oid='public.api_native_startup()'::regprocedure);
  begin
    perform public.api_native_startup();
    raise exception 'missing identity accepted';
  exception when insufficient_privilege then null;
  end;
  insert into auth.users(id) values(u);
  perform set_config('request.jwt.claim.sub',u::text,true);
  perform set_config('request.jwt.claim.role','authenticated',true);
  r := public.api_native_startup();
  assert r->'selected'='null' and r->'overview'='null' and r->'today'='null';
  a := billing.account_of(u);
  l := plants.link_login(a,'sunsynk','Startup fixture',jsonb_build_array(
    jsonb_build_object('id',u||'-1','name','A'),jsonb_build_object('id',u||'-2','name','B')), now());
  ids := array(select plant from plants.login_plants where login=l order by plant);
  perform billing.set_chosen_plants(a,ids,now());
  update plants.plants set time_zone='America/New_York' where id=ids[2];
  perform plants.now_save(ids[1]), plants.now_save(ids[2]);
  set local role authenticated;
  r := public.api_native_startup();
  assert r->'selected'=to_jsonb(ids[1]);
  reset role;
  update public.profiles set prefs=jsonb_build_object('lastPlant',ids[2]) where user_id=u;
  set local role authenticated;
  r := public.api_native_startup();
  assert r=jsonb_build_object('profile',public.api_me(),'account',public.api_account_state(),
    'states',public.api_plant_states(),'selected',ids[2],'overview',public.api_overview(ids[2]),
    'today',public.api_day(null,ids[2])->>'date'), 'exact envelope including local date';
  reset role;
  update plants.now set answer=jsonb_set(answer,'{status}','"paused"') where plant=ids[2];
  assert public.api_native_startup()->'selected'=to_jsonb(ids[1]);
  update plants.now set answer=jsonb_set(answer,'{status}','"paused"') where plant=ids[1];
  r := public.api_native_startup();
  assert r->'selected'=to_jsonb(ids[1]) and r->'overview'='null' and r->'today'='null';
end $$;

-- Use sentinels for reads: only a single call for the expected ID is allowed.
create or replace function public.api_me() returns jsonb language sql stable as
$$ select current_setting('test.profile')::jsonb $$;
create or replace function public.api_plant_states() returns jsonb language sql stable as
$$ select current_setting('test.states')::jsonb $$;
create or replace function public.api_account_state() returns jsonb language sql as
$$ select '{"plants":[{"plant":9,"read_now":true},{"plant":3,"read_now":true},{"plant":5,"read_now":false}]}'::jsonb $$;
create or replace function public.api_overview(p_plant bigint default null) returns jsonb language plpgsql as $$
begin
  if p_plant is distinct from nullif(current_setting('test.expected'),'')::bigint or p_plant is null then
    raise exception 'unexpected overview for %',p_plant;
  end if;
  perform set_config('test.expected','',true);
  if p_plant=99 then raise insufficient_privilege; end if;
  return jsonb_build_object('id',p_plant);
end $$;
do $$
declare c record; r jsonb;
begin
  for c in select * from (values
    ('stale', '{"prefs":{"lastPlant":8},"plants":[{"id":9},{"id":3}]}','[]',9,true),
    ('wrong type', '{"prefs":{"lastPlant":"3"},"plants":[{"id":9},{"id":3}]}','[]',9,true),
    ('missing seat', '{"plants":[{"id":6}]}','[]',6,false),
    ('denied before view', '{"plants":[{"id":5},{"id":7,"view":true}]}','[{"id":7,"view":true}]',5,false),
    ('ordered views','{"plants":[{"id":7,"view":true},{"id":4,"view":true}]}','[{"id":4,"view":true},{"id":7,"view":true}]',7,true),
    ('paused view','{"plants":[{"id":7,"view":true}]}','[{"id":7,"view":true,"state":{"status":"paused"}}]',7,false),
    ('withdrawn','{"plants":[{"id":7,"view":true}]}','[]',null,false),
    ('profile only own','{"plants":[{"id":9}]}','[{"id":9,"view":true}]',null,false),
    ('menu only own','{"plants":[{"id":9,"view":true}]}','[{"id":9}]',null,false),
    ('mixed duplicate','{"plants":[{"id":9},{"id":9,"view":true},{"id":3}]}','[{"id":9}]',3,true)
  ) as cases(label,profile,states,selected,readable) loop
    perform set_config('test.profile',c.profile,true), set_config('test.states',c.states,true),
      set_config('test.expected',case when c.readable then c.selected::text else '' end,true);
    r := public.api_native_startup();
    assert r->'selected'=coalesce(to_jsonb(c.selected),'null') and
      (r->'overview'<>'null')=c.readable and (r->'today'<>'null')=c.readable
      and current_setting('test.expected')='', c.label;
  end loop;
  perform set_config('test.profile','{"plants":[{"id":99,"view":true}]}',true),
    set_config('test.states','[{"id":99,"view":true}]',true),set_config('test.expected','99',true);
  begin
    perform public.api_native_startup();
    raise exception 'overview denial swallowed';
  exception when insufficient_privilege then null;
  end;
  raise notice 'Native startup passed';
end $$;
rollback;
