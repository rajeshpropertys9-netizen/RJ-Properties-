-- RJ Properties CRM V8.9.1
-- Qualified buyer-property matching. Applied to production on 2026-12-23.
-- Owner inventory is surfaced only when core buyer requirements match.
-- Over-budget inventory is review_only and cannot be selected for WhatsApp sharing.
-- No buyer, owner, property, or share-history records are changed.

create or replace function public.match_buyer_properties(p_buyer_id uuid)
returns table(property_id uuid,title text,property_type text,location text,bhk text,price numeric,listing_status text,match_score integer,match_reason text)
language sql security definer set search_path=public,pg_catalog
as $function$
with buyer as (
 select b.*,coalesce(nullif(b.preferred_budget,''),nullif(b.budget,''),'') budget_text
 from public.buyers b where b.id=p_buyer_id
),
tokens as (
 select b.id buyer_id,(m.parts[1])::numeric*
 case when lower(m.parts[3]) in ('lakh','lakhs','lac','lacs','l') then 0.01 else 1 end amount_cr
 from buyer b
 cross join lateral regexp_matches(b.budget_text,'([0-9]+([.][0-9]+)?)[[:space:]]*(crores?|cr|lakhs?|lacs?|lac|l)([^[:alpha:]]|$)','gi') m(parts)
),
token_summary as (
 select buyer_id,min(amount_cr) budget_min,max(amount_cr) budget_max,count(*) token_count from tokens group by buyer_id
),
budget_base as (
 select b.*,
 coalesce(t.budget_min,nullif((regexp_match(b.budget_text,'^[[:space:]]*₹?[[:space:]]*([0-9]+([.][0-9]+)?)[[:space:]]*$'))[1],'')::numeric) parsed_min,
 coalesce(t.budget_max,nullif((regexp_match(b.budget_text,'^[[:space:]]*₹?[[:space:]]*([0-9]+([.][0-9]+)?)[[:space:]]*$'))[1],'')::numeric) parsed_max,
 coalesce(t.token_count,case when b.budget_text ~ '^[[:space:]]*₹?[[:space:]]*[0-9]+([.][0-9]+)?[[:space:]]*$' then 1 else 0 end) token_count,
 (b.budget_text ~* '([[:space:]]to[[:space:]]|[-–])') has_range_separator
 from buyer b left join token_summary t on t.buyer_id=b.id
),
budget as (
 select bb.*,(bb.token_count>=2 and bb.has_range_separator) has_range,(bb.token_count>=1) has_supported_budget,
 case when bb.token_count>=2 and bb.has_range_separator then bb.parsed_min end budget_min,
 case when bb.token_count>=2 and bb.has_range_separator then bb.parsed_max end budget_max,
 case when not(bb.token_count>=2 and bb.has_range_separator) then bb.parsed_max end budget_single
 from budget_base bb
),
public_inventory as (
 select p.id property_id,p.title,p.property_type,coalesce(nullif(p.location,''),p.locality) location,
 p.bhk,p.price,p.listing_status,p.featured,p.updated_at,p.facing,p.construction_age,p.payment_mode,
 (coalesce(p.inventory_source,'')='owner_crm' or exists(select 1 from public.owner_properties op where op.property_id=p.id)) is_owner_inventory,
 case when p.price::numeric>1000 then p.price::numeric/10000000.0 else p.price::numeric end price_cr
 from public.properties p where p.visibility='published' and coalesce(p.listing_status,p.status)='available'
),
private_owner_inventory as (
 select op.property_id,coalesce(nullif(op.title,''),op.property_type,'Owner Property') title,op.property_type,
 op.locality location,op.bhk,coalesce(op.expected_price,op.minimum_price) price,'owner_private'::text listing_status,
 false featured,op.updated_at,op.facing,op.construction_age,op.payment_terms payment_mode,true is_owner_inventory,
 case when coalesce(op.expected_price,op.minimum_price) is null then null
      when coalesce(op.expected_price,op.minimum_price)>1000 then coalesce(op.expected_price,op.minimum_price)/10000000.0
      else coalesce(op.expected_price,op.minimum_price) end price_cr
 from public.owner_properties op left join public.properties linked on linked.id=op.property_id
 where coalesce(op.status,'new') not in ('sold','inactive','deleted','archived')
 and (op.property_id is null or linked.id is null or linked.visibility is distinct from 'published'
      or coalesce(linked.listing_status,linked.status)<>'available')
),
inventory as (select * from public_inventory union all select * from private_owner_inventory),
candidates as (
 select p.*,
 (b.preferred_locations is not null and btrim(b.preferred_locations)<>''
  and exists(select 1 from regexp_split_to_table(b.preferred_locations,'[,;|]') l
             where btrim(l)<>'' and lower(coalesce(p.location,'')) like '%'||lower(btrim(l))||'%')) location_match,
 (case when lower(regexp_replace(coalesce(p.property_type,''),'[^a-z0-9]+',' ','g')) in ('flat apartment','apartment flat','flat','apartment') then 'flat apartment'
       when lower(regexp_replace(coalesce(p.property_type,''),'[^a-z0-9]+',' ','g')) in ('independent house','house') then 'independent house'
       else lower(regexp_replace(coalesce(p.property_type,''),'[^a-z0-9]+',' ','g')) end)
 =
 (case when lower(regexp_replace(coalesce(b.preferred_property_type,''),'[^a-z0-9]+',' ','g')) in ('flat apartment','apartment flat','flat','apartment') then 'flat apartment'
       when lower(regexp_replace(coalesce(b.preferred_property_type,''),'[^a-z0-9]+',' ','g')) in ('independent house','house') then 'independent house'
       else lower(regexp_replace(coalesce(b.preferred_property_type,''),'[^a-z0-9]+',' ','g')) end)
 and nullif(btrim(coalesce(b.preferred_property_type,'')),'') is not null type_match,
 (nullif(btrim(coalesce(b.preferred_bhk,'')),'') is null or lower(b.preferred_bhk)='any'
  or regexp_replace(lower(coalesce(p.bhk,'')),'[^0-9]','','g')=regexp_replace(lower(b.preferred_bhk),'[^0-9]','','g')) bhk_acceptable,
 (nullif(btrim(coalesce(b.preferred_bhk,'')),'') is not null and lower(b.preferred_bhk)<>'any'
  and regexp_replace(lower(coalesce(p.bhk,'')),'[^0-9]','','g')=regexp_replace(lower(b.preferred_bhk),'[^0-9]','','g')) bhk_match,
 (nullif(btrim(coalesce(b.preferred_facing,'')),'') is null or lower(b.preferred_facing)='any' or p.facing is null
  or lower(regexp_replace(coalesce(p.facing,''),'[^a-z]+','','g'))=lower(regexp_replace(b.preferred_facing,'[^a-z]+','','g'))) facing_acceptable,
 (nullif(btrim(coalesce(b.preferred_property_age,'')),'') is null or lower(b.preferred_property_age) in ('any','doesn''t matter')
  or p.construction_age is null or lower(p.construction_age) like '%'||lower(b.preferred_property_age)||'%'
  or lower(b.preferred_property_age) like '%'||lower(p.construction_age)||'%') age_acceptable,
 (nullif(btrim(coalesce(b.preferred_payment_mode,'')),'') is null or lower(b.preferred_payment_mode)='any'
  or p.payment_mode is null or lower(p.payment_mode) like '%'||lower(b.preferred_payment_mode)||'%'
  or lower(b.preferred_payment_mode) like '%'||lower(p.payment_mode)||'%') payment_acceptable,
 case when b.has_supported_budget and b.has_range and b.budget_min is not null and b.budget_max is not null then p.price_cr between b.budget_min and b.budget_max
      when b.has_supported_budget and not b.has_range and b.budget_single is not null then p.price_cr<=b.budget_single else false end within_budget,
 case when p.price_cr is null then false
      when b.has_supported_budget and b.has_range and b.budget_max is not null then p.price_cr>b.budget_max and p.price_cr<=b.budget_max+0.40
      when b.has_supported_budget and not b.has_range and b.budget_single is not null then p.price_cr>b.budget_single and p.price_cr<=b.budget_single+0.40
      else false end slightly_above_budget,
 b.has_supported_budget
 from inventory p cross join budget b
),
categorized as (
 select c.*,case
  when is_owner_inventory and within_budget then 'Owner Inventory — Within Budget'
  when is_owner_inventory and slightly_above_budget then 'Owner Inventory — Up to ₹40L Above Budget'
  when within_budget then 'Within Budget'
  when slightly_above_budget then 'Up to ₹40L Above Budget'
  when is_owner_inventory then 'Owner Inventory — Review Budget'
  when has_supported_budget then 'Above Budget — Buyer Approval Required'
  else 'Best Location Match — Budget Not Specified' end match_category
 from candidates c
 where location_match and type_match and bhk_acceptable and facing_acceptable and age_acceptable and payment_acceptable
)
select p.property_id,p.title,p.property_type,p.location,p.bhk,p.price,
 case when p.has_supported_budget and not p.within_budget and not p.slightly_above_budget and p.price_cr is not null
      then case when p.listing_status='owner_private' then 'owner_private' else 'review_only' end
      when p.price_cr is null and p.is_owner_inventory
      then case when p.listing_status='owner_private' then 'owner_private' else 'review_only' end
      else p.listing_status end listing_status,
 greatest(0,least(100,
  (case when p.type_match then 20 else 0 end)+(case when p.bhk_match then 20 when p.bhk_acceptable then 20 else 0 end)
  +(case when p.location_match then 20 else 0 end)+(case when p.within_budget then 20 when p.slightly_above_budget then 12 else 0 end)
  +(case when p.facing_acceptable and p.facing is not null then 10 else 0 end)
  +(case when p.age_acceptable and p.construction_age is not null then 5 else 0 end)
  +(case when p.payment_acceptable and p.payment_mode is not null then 5 else 0 end)
 ))::integer match_score,
 concat_ws(', ',p.match_category,
  case when p.is_owner_inventory then 'Owner inventory — manual review' end,
  case when p.type_match then 'Property type' end,case when p.bhk_match then 'BHK' end,
  case when p.location_match then 'Preferred location' end,
  case when p.within_budget then 'Within budget'
       when p.slightly_above_budget then 'Up to ₹40 lakh above budget'
       when p.has_supported_budget then 'Price exceeds buyer budget — approval required'
       when p.price_cr is null then 'Asking price not recorded' end,
  case when p.facing_acceptable and p.facing is not null then 'Facing preference' end,
  case when p.age_acceptable and p.construction_age is not null then 'Property age preference' end,
  case when p.payment_acceptable and p.payment_mode is not null then 'Payment preference' end,
  case when p.listing_status='owner_private' then 'Not published — private owner intake'
       when p.listing_status='review_only' then 'Do not share until reviewed' else 'Available' end
 ) match_reason
from categorized p
order by case
 when p.match_category='Within Budget' then 1 when p.match_category='Owner Inventory — Within Budget' then 2
 when p.match_category='Up to ₹40L Above Budget' then 3 when p.match_category='Owner Inventory — Up to ₹40L Above Budget' then 4
 when p.match_category='Owner Inventory — Review Budget' then 5
 when p.match_category='Above Budget — Buyer Approval Required' then 6 else 7 end,
 match_score desc,p.featured desc,p.updated_at desc
limit 50;
$function$;
revoke all on function public.match_buyer_properties(uuid) from public,anon,authenticated;
grant execute on function public.match_buyer_properties(uuid) to service_role;
