-- V8.9.1: normalize "East" and "East Facing" as the same facing preference.
-- This is a function-only DDL update; it does not modify or delete CRM records.
do $migration$
declare
  v_definition text;
  v_old text := 'or lower(regexp_replace(coalesce(p.facing,''''),''[^a-z]+'','''',''g''))=lower(regexp_replace(b.preferred_facing,''[^a-z]+'','''',''g''))) facing_acceptable,';
  v_new text := 'or replace(lower(regexp_replace(coalesce(p.facing,''''),''[^a-z]+'','''',''g'')),''facing'','''')=replace(lower(regexp_replace(b.preferred_facing,''[^a-z]+'','''',''g'')),''facing'',''''))) facing_acceptable,';
begin
  select pg_get_functiondef('public.match_buyer_properties(uuid)'::regprocedure)
    into v_definition;
  if position(v_old in v_definition)=0 then
    raise exception 'Expected facing comparison was not found; refusing to change the function.';
  end if;
  v_definition := replace(v_definition,v_old,v_new);
  execute v_definition;
end
$migration$;
