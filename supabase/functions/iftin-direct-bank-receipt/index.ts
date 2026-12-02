import { createClient } from "https://esm.sh/@supabase/supabase-js@2.57.4";
const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{"Content-Type":"application/json"}});
async function equal(a:string,b:string){
 const enc=new TextEncoder();
 const [x,y]=await Promise.all([crypto.subtle.digest("SHA-256",enc.encode(a)),crypto.subtle.digest("SHA-256",enc.encode(b))]);
 const p=new Uint8Array(x),q=new Uint8Array(y); let d=0;for(let i=0;i<p.length;i++)d|=p[i]^q[i];return d===0;
}
Deno.serve(async(req)=>{
 if(req.method!=="POST")return json({status:false},405);
 const key=Deno.env.get("IFTIN_DIRECT_GATEWAY_SECRET");
 const supplied=req.headers.get("Authorization")??"";
 if(!key||key.length<32)return json({status:false,message:"Service unavailable"},503);
 if(supplied.length>1024||!await equal(supplied,"Bearer "+key))return json({status:false,message:"Unauthorized"},401);
 try{
  const raw=await req.text();if(raw.length>65536)return json({status:false},413);
  let payload;try{payload=JSON.parse(raw)}catch{return json({status:false},400)}
  const base=Deno.env.get("SUPABASE_URL")!,service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const db=createClient(base,service,{auth:{persistSession:false}});
  const {data:r,error}=await db.rpc("salaam_accept_gateway_receipt",{p_payload:payload});
  if(error||!r)return json({status:false,message:"Receipt not confirmed"},500);
  if(r.state==="review")return json({status:false,message:"Receipt requires review"},409);
  if(r.state==="ignored"||r.state==="unmatched")return json({status:true,receipt_state:r.state});
  if(r.state!=="ready"||!r.receipt_id)return json({status:false},409);
  const {data:o,error:oe}=await db.rpc("salaam_create_direct_order",{p_receipt_id:r.receipt_id});
  if(oe||!o)return json({status:false,message:"Order uncertain"},503);
  if(o.state==="disabled")return json({status:true,receipt_state:"staged"});
  if(o.state!=="created")return json({status:true,receipt_state:"review"});
  const {data:c,error:ce}=await db.rpc("salaam_claim_direct_dispatch",{p_receipt_id:r.receipt_id});
  if(ce||!c)return json({status:false,message:"Dispatch uncertain"},503);
  if(c.state!=="processing"||!c.attempt_id)return json({status:true,receipt_state:c.state==="queued"?"queued":"review"});
  let note="Activation request uncertain";
  try{
   const res=await fetch(base+"/functions/v1/activate-package",{method:"POST",redirect:"error",headers:{"Content-Type":"application/json","Authorization":"Bearer "+service,"apikey":service},body:JSON.stringify({orderId:c.order_id,providerName:c.provider_name,receiverPhone:c.receiver_phone}),signal:AbortSignal.timeout(12000)});
   note="Activation HTTP "+res.status;
   await res.body?.cancel();
  }catch{/* never blindly resend */}
  const {data:f,error:fe}=await db.rpc("salaam_finish_direct_dispatch",{p_receipt_id:r.receipt_id,p_attempt:c.attempt_id,p_note:note});
  if(fe)return json({status:false,message:"Dispatch requires reconciliation"},503);
  return json({status:true,receipt_state:f==="queued"?"queued":"review"});
 }catch{return json({status:false,message:"Server error"},500)}
});