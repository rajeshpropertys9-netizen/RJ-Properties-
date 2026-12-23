-- Above-budget inventory must never be shareable until the buyer's recorded budget is updated.
-- Idempotent function-only DDL; no CRM rows are modified or deleted.
do $migration$
declare
  v_definition text;
  v_old text := 'when p.has_supported_budget and not p.within_budget and not p.slightly_above_budget';
  v_new text := 'when p.has_supported_budget and not p.within_budget';
begin
  select pg_get_functiondef('public.match_buyer_properties(uuid)'::regprocedure)
    into v_definition;
  if position(v_old in v_definition)>0 then
    v_definition := replace(v_definition,v_old,v_new);
    execute v_definition;
  elsif position(v_new in v_definition)=0 then
    raise exception 'Expected budget-share guard was not found; refusing to change the function.';
  end if;
end
$migration$;
