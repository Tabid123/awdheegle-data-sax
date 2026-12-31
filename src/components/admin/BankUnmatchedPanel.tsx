import React, { useCallback, useEffect, useState } from 'react';
import { supabase } from '@/integrations/supabase/client';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogFooter } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';

export type BankReceipt = { id:string; tran_no:string; amount:number|string; sender_phone:string|null; receiver_phone:string|null; narration:string|null; created_at:string; reason:string|null; matched_order_id:string|null; matched_payment_id:string|null };
type Snapshot = { bank:BankReceipt[]; duplicate_sms_ids:string[]; bank_count:number; sms_count:number; total:number };
export function useBankUnmatched() {
  const [snapshot,setSnapshot]=useState<Snapshot|null>(null);
  const [error,setError]=useState(false);
  const refresh=useCallback(async()=>{
    const {data,error}=await (supabase as any).rpc('bank_unmatched_snapshot',{p_start:null,p_end:null,p_count_only:false});
    if(error||!data){setError(true);return;}
    setSnapshot(data);setError(false);
  },[]);
  useEffect(()=>{
    void refresh();
    const ch=supabase.channel('unmatched-bank-and-sms').on('postgres_changes',{event:'*',schema:'public',table:'bank_transactions'},()=>void refresh())
      .on('postgres_changes',{event:'*',schema:'public',table:'payment_receipts'},()=>void refresh()).subscribe();
    // Fallback if bank_transactions is not in the realtime publication.
    const timer=window.setInterval(()=>void refresh(),30000);
    return ()=>{window.clearInterval(timer);void supabase.removeChannel(ch);};
  },[refresh]);
  return {snapshot,error,refresh};
}
const reasonLabels:Record<string,string>={
  invalid_narration:'Faahfaahinta ama lambarka diraha ma saxna',
  ambiguous_or_missing_receiver:'Faahfaahinta waa madhan, lambar aan sax ahayn ama laba lambar ayaa ku jira',
  invalid_phone_format:'Lambarka qaataha ama diraha ma saxna',
  pending_receiver_or_amount_mismatch:'Qaataha ama lacagtu kama mid aha dalabka la sugayo',
  ambiguous_pending_payments:'Dalabyo badan oo isku mid ah',
  pending_changed_or_mismatched:'Dalabka la sugayo wuu isbeddelay',
  pending_requires_review:'Dalabka la sugayo wuxuu u baahan yahay hubin',
  pending_package_unavailable:'Xirmada dalabka la sugayo lama heli karo',
  no_exact_package:'Xirmo qiimahan ah lama helin',
  ambiguous_packages:'Xirmooyin badan ayaa leh qiimahan',
  no_pending_payment:'Dalab la sugayo lama helin',
  provider_not_verified:'Shirkadda lambarka lama xaqiijin',
  reference_already_used:'Tixraaca lacagta hore ayaa loo isticmaalay',
  blocked_phone:'Lambarka waa xiran yahay',
  invalid_or_blocked_phone:'Lambarka diraha ama qaataha ma saxna ama waa xiran yahay',
  package_price_or_provider_mismatch:'Xirmada ama shirkadda kuma habboona lambarka qaataha',
  receipt_already_handled:'Lacagtan hore ayaa loo maareeyey',
  unmatched_receipt:'Dalab ku habboon lama helin'
};
function customerDetail(narration:string|null) {
  return (narration||'').split(/#\s*By\s*:/i)[0].split('#').map(x=>x.trim()).filter(x=>x&&!/^EX\s*:\s*\d+$/i.test(x)).join(' # ');
}
export function BankUnmatchedPanel({rows,failed,refresh}:{rows:BankReceipt[];failed:boolean;refresh:()=>Promise<void>}) {
  const [target,setTarget]=useState<BankReceipt|null>(null);
  const [receiver,setReceiver]=useState('');
  const [providers,setProviders]=useState<{id:string;provider_name:string}[]>([]);
  const [categories,setCategories]=useState<{id:string;category_name:string;provider_id:string|null}[]>([]);
  const [packages,setPackages]=useState<{id:string;package_name:string;data_amount:string|null;selling_price:number|null;provider_id:string;category_id:string|null}[]>([]);
  const [providerId,setProviderId]=useState('');
  const [categoryId,setCategoryId]=useState('');
  const [deleting,setDeleting]=useState(false);
  const [packageId,setPackageId]=useState('');
  const [busy,setBusy]=useState(false);
  const [loading,setLoading]=useState(false);
  const [message,setMessage]=useState('');
  useEffect(()=>{
    let active=true;
    if(!target){setProviders([]);setCategories([]);setPackages([]);return;}
    setLoading(true);
    Promise.all([
      supabase.from('data_packages_config').select('id,package_name,data_amount,selling_price,provider_id,category_id').eq('is_active',true).or('is_discovery_root.eq.false,is_discovery_root.is.null').or('is_ussd_only.eq.false,is_ussd_only.is.null').gt('cost_price',0).gt('selling_price',0).order('selling_price'),
      supabase.from('providers_config').select('id,provider_name').eq('is_active',true).order('sort_order'),
      supabase.from('package_categories').select('id,category_name,provider_id').eq('is_active',true).order('sort_order')
    ]).then(([p,v,c])=>{
      if(!active)return;
      if(p.error||v.error||c.error){setMessage('Xirmooyinka lama soo qaadi karin. Xir oo dib u fur.');setPackages([]);setProviders([]);setCategories([]);}
      else {setProviders(v.data||[]);setCategories(c.data||[]);setPackages(p.data||[]);}
      setLoading(false);
    }).catch(()=>{if(active){setMessage('Xirmooyinka lama soo qaadi karin. Xir oo dib u fur.');setLoading(false);}});
    return()=>{active=false;};
  },[target]);
  const providerPackages=packages.filter(p=>p.provider_id===providerId);
  const availableCategories=categories.filter(c=>c.provider_id===providerId||providerPackages.some(p=>p.category_id===c.id));
  const hasUncategorized=providerPackages.some(p=>!p.category_id);
  const availablePackages=providerPackages.filter(p=>categoryId==='uncategorized'?!p.category_id:p.category_id===categoryId).sort((a,b)=>Number(Number(b.selling_price)===Number(target?.amount))-Number(Number(a.selling_price)===Number(target?.amount))||Number(a.selling_price)-Number(b.selling_price));
  const selectedPackage=availablePackages.find(p=>p.id===packageId);
  const priceDiff=selectedPackage?Math.round((Number(selectedPackage.selling_price)-Number(target?.amount))*100)/100:0;
  async function dismiss(r:BankReceipt){
    if(busy||deleting||!window.confirm('Ma hubtaa inaad lacagtaan ka saarayso Unmatched? Diiwaanka bankiga waa la haynayaa, xirmona lama dirayo.'))return;
    setDeleting(true);setMessage('');
    try{
      const {data,error}=await (supabase as any).rpc('bank_dismiss_unmatched',{p_id:r.id});
      if(error||data!==true)throw new Error('Dismiss not confirmed');
      setMessage('Lacagta waa laga saaray Unmatched.');
    }catch{setMessage('Lacagta lama saari karin ama dalab ayaa lala xiriiriyey. Cusboonaysii liiska.');}
    finally{setDeleting(false);await refresh();}
  }
  async function submit(){
    if(!target||busy||!selectedPackage||!/^(\+?252|0)?[0-9]{9}$/.test(receiver.trim())){setMessage('Geli lambar sax ah oo dooro xirmo');return;}
    setBusy(true);setMessage('');
    try{
      const {data,error}=await supabase.functions.invoke('bank-manual-match',{body:{receiptId:target.id,receiver:receiver.trim(),packageId,selectedPrice:Number(selectedPackage.selling_price)}});
      if(error)throw error;
      if(data?.state==='delivered')setMessage('Xirmadii waa la gaarsiiyey; lacagta waa la waafajiyey.');
      else if(data?.state==='queued')setMessage('Dalabka waa la abuuray oo safka dirista ayuu ku jiraa. Lama dirayo mar labaad.');
      else if(data?.order_id)setMessage('Dalab hore ayaa jira. Hubi dalabkaas; ha abuurin mid kale.');
      else {setMessage(reasonLabels[data?.reason]||data?.reason||'Dalabka lama xaqiijin; dib u eeg.');return;}
      setTarget(null);
    }catch(e:any){setMessage('Natiijada lama xaqiijin. Cusboonaysii liiska ka hor intaadan isku dayin.');}
    finally{setBusy(false);await refresh();}
  }
  return <section className="mb-4 rounded-lg border p-3 space-y-3">
    <div className="flex items-center justify-between gap-2"><h3 className="font-semibold">Bank · Unmatched ({rows.length})</h3><Button size="sm" variant="outline" onClick={()=>void refresh()}>Cusboonaysii</Button></div>
    {failed&&<p role="alert" className="text-sm text-destructive">Lacagaha bankiga lama soo qaadi karin.</p>}
    {message&&<p role="status" className="text-sm border rounded p-2">{message}</p>}
    {!failed&&rows.length===0&&<p className="text-sm text-muted-foreground">Ma jiro lacag bank oo unmatched ah muddadan.</p>}
    {rows.map(r=><div key={r.id} className="border rounded-md p-3 space-y-2 text-sm">
      <div className="flex flex-wrap justify-between gap-2"><span><Badge variant="outline">Bank</Badge> <span className="font-mono">{r.sender_phone||'Diraha lama yaqaan'}</span></span><strong>${Number(r.amount).toFixed(2)}</strong></div>
      <p className="break-words">Faahfaahin: {customerDetail(r.narration)||'Madhan'}</p>
      <p className="text-muted-foreground text-xs break-all">Tixraac: {r.tran_no} · {new Date(r.created_at).toLocaleString('en-GB',{timeZone:'Africa/Mogadishu'})}</p>
      <p className="text-xs">{reasonLabels[r.reason||'']||r.reason||'Lama waafajin'}</p>
      {r.matched_order_id||r.matched_payment_id?<p className="text-xs font-medium text-muted-foreground">Dalab hore ayaa lala xiriiriyey — hubi xaaladda dirista, mar kale ha dirin.</p>:<div className="flex gap-2 flex-wrap"><Button size="sm" variant="outline" disabled={busy||deleting} onClick={()=>{setTarget(r);setReceiver('');setProviderId('');setCategoryId('');setPackageId('');setMessage('');setLoading(true);}}>Dib u dir</Button><Button size="sm" variant="destructive" disabled={busy||deleting} onClick={()=>void dismiss(r)}>Delete</Button></div>}
    </div>)}
    <Dialog open={!!target} onOpenChange={o=>{if(!o&&!busy)setTarget(null);}}>
      <DialogContent className="max-w-md max-h-[90dvh] overflow-y-auto"><DialogHeader><DialogTitle>Dib u dir lacagta bankiga</DialogTitle></DialogHeader>
        <p className="text-sm text-muted-foreground">Tix: {target?.tran_no} · Lacag: ${Number(target?.amount||0).toFixed(2)}</p>
        <label className="text-sm">Lambarka qaataha<Input value={receiver} onChange={e=>setReceiver(e.target.value)} placeholder="61XXXXXXX" disabled={busy}/></label>
        <label className="text-sm">Shirkadda
          <select className="w-full rounded-md border bg-background p-2" value={providerId} onChange={e=>{setProviderId(e.target.value);setCategoryId('');setPackageId('');}} disabled={busy||loading}>
            <option value="">{loading?'Sugaya...':'Dooro shirkad'}</option>{providers.map(p=><option key={p.id} value={p.id}>{p.provider_name}</option>)}
          </select>
        </label>
        <label className="text-sm">Category
          <select className="w-full rounded-md border bg-background p-2" value={categoryId} onChange={e=>{setCategoryId(e.target.value);setPackageId('');}} disabled={busy||loading||!providerId}>
            <option value="">Dooro category</option>{availableCategories.map(c=><option key={c.id} value={c.id}>{c.category_name}</option>)}{hasUncategorized&&<option value="uncategorized">Category la'aan</option>}
          </select>
        </label>
        <label className="text-sm">Xirmada
          <select className="w-full rounded-md border bg-background p-2" value={packageId} onChange={e=>setPackageId(e.target.value)} disabled={busy||loading||!categoryId}>
            <option value="">Dooro xirmo</option>{availablePackages.map(p=><option key={p.id} value={p.id}>{p.package_name} · {p.data_amount||''} · ${Number(p.selling_price).toFixed(2)}</option>)}
          </select>
        </label>
        {categoryId&&!availablePackages.length&&<p className="text-sm text-muted-foreground">Category-gan xirmo la diri karo kuma jirto.</p>}
        {selectedPackage&&priceDiff!==0&&<p role="alert" className="text-sm rounded-md border p-2 text-amber-700">Lacagta bankiga: ${Number(target?.amount).toFixed(2)}. Qiimaha xirmada: ${Number(selectedPackage.selling_price).toFixed(2)}. {priceDiff>0?'Xirmadu way ka qaalisan tahay lacagta la helay.':'Lacagta la helay way ka badan tahay qiimaha xirmada.'} Hubi farqiga ka hor dirista.</p>}
        {message&&<p role="status" className="text-sm">{message}</p>}
        <DialogFooter><Button variant="outline" disabled={busy} onClick={()=>setTarget(null)}>Jooji</Button><Button disabled={busy||loading||!selectedPackage||!/^(\+?252|0)?[0-9]{9}$/.test(receiver.trim())} onClick={()=>{if(window.confirm(priceDiff!==0?'Qiimaha xirmada iyo lacagta bankiga way kala duwan yihiin. Ma xaqiijinaysaa dirista?':'Ma hubtaa lambarka iyo xirmada? Lacagtan hal dalab ayaa loo abuuri karaa.'))void submit();}}>{busy?'Sugaya...':'Xaqiiji oo dir'}</Button></DialogFooter>
      </DialogContent>
    </Dialog>
  </section>;
}
