import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.57.4';
const cors={'Access-Control-Allow-Origin':'*','Access-Control-Allow-Headers':'authorization, x-client-info, apikey, content-type','Access-Control-Allow-Methods':'POST, OPTIONS'};
const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{...cors,'Content-Type':'application/json'}});
const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
Deno.serve(async(req)=>{
 if(req.method==='OPTIONS')return new Response(null,{headers:cors});
 if(req.method!=='POST')return json({error:'Method not allowed'},405);
 const base=Deno.env.get('SUPABASE_URL')!,service=Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
 const token=(req.headers.get('Authorization')??'').replace(/^Bearer\s+/i,'').trim();
 if(!token)return json({error:'Unauthorized'},401);
 try{
  const db=createClient(base,service,{auth:{persistSession:false}});
  const {data:userData,error:userError}=await db.auth.getUser(token);
  const uid=userData?.user?.id;
  if(userError||!uid)return json({error:'Unauthorized'},401);
  const {data:admin,error:adminError}=await db.rpc('is_admin',{_user_id:uid});
  if(adminError||admin!==true)return json({error:'Forbidden'},403);
  const body=await req.json();
  if(!uuid.test(body?.receiptId??'')||!uuid.test(body?.packageId??'')||typeof body?.receiver!=='string'||!/^(\+?252|0)?[0-9]{9}$/.test(body.receiver.trim()))return json({error:'Invalid receiver or package'},400);
  const args={p_id:body.receiptId,p_receiver:body.receiver.trim(),p_package:body.packageId,p_admin:uid};
  const hasSelectedPrice=body.selectedPrice!==undefined;
  if(hasSelectedPrice&&(typeof body.selectedPrice!=='number'||!Number.isFinite(body.selectedPrice)||body.selectedPrice<=0))return json({error:'Invalid selected price'},400);
  const {data:r,error}=hasSelectedPrice
    ?await db.rpc('bank_manual_create_selected',{...args,p_selected_price:body.selectedPrice})
    :await db.rpc('bank_manual_create',args);
  if(error||!r)return json({error:'Order not confirmed; refresh before retrying'},503);
  if(r.state!=='reserved')return json(r);
  let note='Manual dispatch uncertain; review existing order; do not resend automatically';
  try{
   const {data:q,error:qe}=await db.from('delivery_queue').select('id').eq('order_id',r.order_id).limit(1);
   if(qe)throw new Error('Queue lookup failed');
   if(q?.length)note='Manual order already queued';
   else {
    const res=await fetch(base+'/functions/v1/activate-package',{method:'POST',redirect:'error',headers:{'Content-Type':'application/json','Authorization':'Bearer '+service,'apikey':service},body:JSON.stringify({orderId:r.order_id,providerName:r.provider_name,receiverPhone:r.receiver_phone}),signal:AbortSignal.timeout(12000)});
    note='Manual activation HTTP '+res.status+'; await delivery confirmation';await res.body?.cancel();
   }
  }catch{/* never retry an ambiguous dispatch */}
  const {data:f,error:fe}=await db.rpc('bank_manual_finish',{p_id:body.receiptId,p_order:r.order_id,p_note:note});
  if(fe||!f)return json({state:'review',order_id:r.order_id,reason:'Dispatch requires review'});
  return json(f);
 }catch{return json({error:'Request failed; refresh before retrying'},503)}
});