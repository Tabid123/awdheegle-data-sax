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
  if(body?.confirmed!==true||!uuid.test(body?.orderId??'')||!uuid.test(body?.requestId??'')||typeof body?.receiver!=='string'||!/^(\+?252|0)?[0-9]{9}$/.test(body.receiver.trim()))return json({error:'Invalid request'},400);
  const {data:r,error}=await db.rpc('admin_reserve_order_resend',{p_order_id:body.orderId,p_receiver:body.receiver.trim(),p_request_id:body.requestId,p_admin:uid});
  if(error||!r)return json({state:'review'});
  if(r.state!=='reserved')return json(r);
  try{
   const res=await fetch(base+'/functions/v1/activate-package',{method:'POST',redirect:'error',headers:{'Content-Type':'application/json','Authorization':'Bearer '+service,'apikey':service},body:JSON.stringify({orderId:r.order_id,providerName:r.provider_name,receiverPhone:r.receiver_phone}),signal:AbortSignal.timeout(12000)});
   await res.body?.cancel();
  }catch{/* Never retry an uncertain dispatch. */}
  const {data:q,error:qe}=await db.from('delivery_queue').select('id,status').eq('order_id',r.order_id);
  if(qe||!q?.length)return json({state:'review',order_id:r.order_id});
  return json({state:'queued',order_id:r.order_id});
 }catch{return json({state:'review'});}
});
