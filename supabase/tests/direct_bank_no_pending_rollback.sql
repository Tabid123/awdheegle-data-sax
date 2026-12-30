-- Isolated rollback test only: never call a carrier or activation endpoint.
begin;
set local session_replication_role = replica;
do $test$
declare a text; pkg uuid; prov uuid; amount numeric; pending_wrong uuid; pending_exact uuid; bid uuid; oid uuid; r jsonb; t text:='TEST-DIRECT-NO-PENDING-'||gen_random_uuid(); n text; badid uuid; admin_id uuid; manual_id uuid; otherid uuid; bad_account_id uuid;
begin
 select account_no into a from public.salaam_verified_accounts where enabled limit 1;
 select (p->'package'->>'package_id')::uuid,(p->'package'->>'provider_id')::uuid,d.selling_price into pkg,prov,amount from public.data_packages_config d cross join lateral (select public.salaam_bank_package_preview('619999992',d.selling_price,null) p) x where p->>'state'='candidate' limit 1;
 if a is null or pkg is null then raise exception 'missing fixture'; end if;
 -- No prior order required.
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t||'-none',a,amount,'CR','USD','#619999992#By: 619999995 #REF:1','unmatched',true) returning id into bid;
 r:=public.salaam_stage_direct_topup(bid,null); if r->>'state' is distinct from 'ready' then raise exception 'direct without pending %',r; end if;
 r:=public.salaam_create_direct_order(bid); if r->>'state' is distinct from 'created' then raise exception 'direct without pending create %',r; end if;
 -- Same payer can buy for any other recipient, regardless of unrelated pending online orders.
 insert into public.pending_online_payments(sender_phone,receiver_phone,expected_amount,package_id,provider_id,status) values('619999994','619999993',amount,pkg,prov,'pending') returning id into pending_wrong;
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t||'-different',a,amount,'CR','USD','#619999992#By: 619999994 #REF:1','unmatched',true) returning id into bid;
 r:=public.salaam_stage_direct_topup(bid,null); if r->>'state' is distinct from 'ready' then raise exception 'direct with unrelated pending blocked %',r; end if;
 -- A new exact pending order arriving between staging and create must not change the direct order.
 insert into public.pending_online_payments(sender_phone,receiver_phone,expected_amount,package_id,provider_id,status) values('619999994','619999992',amount,pkg,prov,'pending') returning id into pending_exact;
 r:=public.salaam_create_direct_order(bid); if r->>'state' is distinct from 'created' then raise exception 'direct create blocked by pending %',r; end if; oid:=(r->>'order_id')::uuid;
 if (select receiver_phone from public.orders where id=oid) is distinct from '619999992' or (select matched_payment_id from public.bank_transactions where id=bid) is not null then raise exception 'direct linked to pending or wrong recipient'; end if;
 if (select count(*) from public.pending_online_payments where id in (pending_wrong,pending_exact) and status='pending')<>2 then raise exception 'pending online consumed'; end if;
 r:=public.salaam_create_direct_order(bid); if r->>'duplicate' is distinct from 'true' or r->>'order_id' is distinct from oid::text or (select count(*) from public.orders where tx_id='salaam:'||t||'-different')<>1 then raise exception 'duplicate auto order allowed'; end if;
 -- Another direct payment, even when the payer has an exact pending online order.
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t||'-exact',a,amount,'CR','USD','#619999992#By: 619999994 #REF:1','unmatched',true) returning id into otherid;
 r:=public.salaam_stage_direct_topup(otherid,null); if r->>'state' is distinct from 'ready' then raise exception 'exact pending blocks direct %',r; end if;
 if (select pending_payment_id from public.salaam_direct_topup_intents where bank_transaction_id=otherid) is not null then raise exception 'direct staging claims a pending'; end if;
 r:=public.salaam_create_direct_order(otherid); if r->>'state' is distinct from 'created' then raise exception 'second direct create %',r; end if;
 -- Invalid details never create orders.
 foreach n in array array['##By: 619999994 #REF:1','#Internet iyo ku hadal#By: 619999994 #REF:1','#5699#By: 619999994 #REF:1','#619999992#619999993#By: 619999994 #REF:1'] loop
  insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t||'-invalid-'||gen_random_uuid(),a,amount,'CR','USD',n,'unmatched',true) returning id into badid;
  r:=public.salaam_stage_direct_topup(badid,null); if r->>'state' is distinct from 'unmatched' then raise exception 'invalid accepted %',r; end if;
  if (select matched_order_id from public.bank_transactions where id=badid) is not null then raise exception 'invalid linked'; end if;
 end loop;
 -- Unverified account cannot create (even if staged).
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t||'-unverified','TEST-NO-DELIVERY',amount,'CR','USD','#619999992#By: 619999994 #REF:1','unmatched',true) returning id into bad_account_id;
 r:=public.salaam_stage_direct_topup(bad_account_id,null);
 r:=public.salaam_create_direct_order(bad_account_id); if r->>'reason' is distinct from 'bank_account_not_verified' then raise exception 'unverified allowed %',r; end if;
 -- Manual direct order may correct a bad detail without consuming a pending online order.
 select id into admin_id from auth.users where public.is_admin(id) limit 1;
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,parsed_sender_phone,match_status,iftin_direct_gateway) values(t||'-manual',a,amount,'CR','USD','#5699#By: 619999994 #REF:1','619999994','unmatched',true) returning id into manual_id;
 r:=public.bank_manual_create(manual_id,'619999992',pkg,admin_id);
 if r->>'state' is distinct from 'reserved' or (select matched_payment_id from public.bank_transactions where id=manual_id) is not null then raise exception 'manual direct blocked or linked %',r; end if;
 if (select count(*) from public.pending_online_payments where id in (pending_wrong,pending_exact) and status='pending')<>2 then raise exception 'manual consumed pending'; end if;
 -- Legacy path still requires exact recipient match; use a different payer to avoid exact pending.
 insert into public.pending_online_payments(sender_phone,receiver_phone,expected_amount,package_id,provider_id,status) values('619999996','619999993',amount,pkg,prov,'pending');
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t||'-legacy','TEST-NO-DELIVERY',amount,'CR','USD','#619999992#By: 619999996 #REF:1','unmatched',false) returning id into badid;
 r:=public.salaam_stage_direct_topup(badid,null); if r->>'reason' is distinct from 'pending_receiver_or_amount_mismatch' then raise exception 'legacy mismatch not rejected %',r; end if;
end $test$;
rollback;