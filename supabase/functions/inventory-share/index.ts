import { createClient } from "jsr:@supabase/supabase-js@2";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"GET,POST,OPTIONS"};
const reply=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{...cors,"content-type":"application/json"}});
Deno.serve(async(req:Request)=>{
 if(req.method==="OPTIONS") return new Response("ok",{headers:cors});
 if(req.method!=="GET"&&req.method!=="POST") return reply({error:"Method not allowed"},405);
 const authorization=req.headers.get("Authorization"); if(!authorization)return reply({error:"Sign in required"},401);
 const url=Deno.env.get("SUPABASE_URL"),anon=Deno.env.get("SUPABASE_ANON_KEY"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
 if(!url||!anon||!service)return reply({error:"Server configuration unavailable"},503);
 const userClient=createClient(url,anon,{global:{headers:{Authorization:authorization}}}),admin=createClient(url,service);
 const {data:{user},error:authError}=await userClient.auth.getUser(); if(authError||!user)return reply({error:"Invalid session"},401);
 const {data:adminUser,error:adminError}=await admin.from("admin_users").select("role").eq("user_id",user.id).maybeSingle();
 if(adminError||!adminUser)return reply({error:"Admin access required"},403);
 try{
  if(req.method==="GET"){
   const buyerId=new URL(req.url).searchParams.get("buyer_id"); if(!buyerId)return reply({error:"buyer_id required"},400);
   const {data,error}=await admin.from("property_share_history").select("id,buyer_id,property_id,share_status,share_count,last_shared_at,last_confirmed_at,property_snapshot").eq("buyer_id",buyerId).order("last_shared_at",{ascending:false});
   if(error)throw error; return reply({data:data||[]});
  }
  const body=await req.json(),buyerId=String(body.buyer_id||""),propertyId=String(body.property_id||""),action=String(body.action||"open");
  if(!buyerId||!propertyId)return reply({error:"buyer_id and property_id are required"},400);
  const [{data:buyer,error:be},{data:property,error:pe}]=await Promise.all([
   admin.from("buyers").select("id,name,phone").eq("id",buyerId).maybeSingle(),
   admin.from("properties").select("id,title,property_type,location,bhk,price,media,map_url,video_url,area_sqft,built_up_area,plot_area,facing,amenities,visibility,listing_status").eq("id",propertyId).maybeSingle()
  ]);
  if(be)throw be;if(pe)throw pe;if(!buyer||!property)return reply({error:"Buyer or property not found"},404);
  // Confirming a previously shared message is a history action; new opens/resends
  // must pass the same live buyer-matching function used by Match & Share.
  if(action==="open"||action==="resend"){
   const {data:matches,error:matchError}=await admin.rpc("match_buyer_properties",{p_buyer_id:buyerId});
   if(matchError)throw matchError;
   const eligible=(matches||[]).find((m:any)=>String(m.property_id)===propertyId);
   if(!eligible)return reply({error:"This property does not meet the buyer's recorded location, property type, BHK or other matching requirements. It was not shared."},409);
   if(eligible.listing_status!=="available")return reply({error:"This property is review-only, outside the buyer's recorded budget, or not yet published. Update the buyer's approved requirements or property details before sharing."},409);
  }
  if(action==="resend"){
   if(body.confirm_resend!==true)return reply({error:"Explicit resend confirmation is required."},400);
   if(property.visibility!=="published"||String(property.listing_status||"").toLowerCase()!=="available")return reply({error:"Only published and available properties can be shared."},409);
   const {data:existing,error:lookupError}=await admin.from("property_share_history").select("id,share_count").eq("buyer_id",buyerId).eq("property_id",propertyId).maybeSingle();
   if(lookupError)throw lookupError;
   if(!existing)return reply({error:"No previous share exists for this buyer and property. Refresh Match & Share and try again."},404);
   const {data,error}=await admin.from("property_share_history").update({share_status:"composer_opened",share_count:Number(existing.share_count||1)+1,last_shared_at:new Date().toISOString(),property_snapshot:{title:property.title,location:property.location,price:property.price,updated_at:property.updated_at||null},updated_at:new Date().toISOString()}).eq("buyer_id",buyerId).eq("property_id",propertyId).select().single();
   if(error)throw error;return reply({ok:true,resend:true,data,buyer:{name:buyer.name,phone:buyer.phone},property});
  }
  if(action==="confirm"){
   const {data,error}=await admin.from("property_share_history").update({share_status:"sent_confirmed",last_confirmed_at:new Date().toISOString(),updated_at:new Date().toISOString()}).eq("buyer_id",buyerId).eq("property_id",propertyId).select().single();
   if(error)throw error;return reply({data});
  }
  if(action!=="open")return reply({error:"Unsupported action"},400);
  const snapshot={title:property.title,location:property.location,price:property.price,updated_at:property.updated_at||null};
  const {data:existing,error:lookupError}=await admin.from("property_share_history").select("*").eq("buyer_id",buyerId).eq("property_id",propertyId).maybeSingle();
  if(lookupError)throw lookupError;
  if(existing)return reply({duplicate:true,history:existing,error:"This property was already shared with this buyer. Duplicate inventory sharing is blocked."},409);
  if(property.visibility!=="published"||String(property.listing_status||"").toLowerCase()!=="available")return reply({error:"Only published and available properties can be shared."},409);
  const {data:result,error:insertError}=await admin.from("property_share_history").insert({buyer_id:buyerId,property_id:propertyId,shared_by:user.id,share_status:"composer_opened",property_snapshot:snapshot}).select().single();
  if(insertError){if(insertError.code==="23505")return reply({duplicate:true,error:"This property was just shared with this buyer. Refresh share history before retrying."},409);throw insertError;}
  return reply({ok:true,data:result,buyer:{name:buyer.name,phone:buyer.phone},property});
 }catch(e){return reply({error:e instanceof Error?e.message:"Server error"},400)}
});