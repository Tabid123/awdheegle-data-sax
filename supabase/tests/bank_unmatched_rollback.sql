-- Run only in an isolated test database (or explicitly approved rollback session).
-- Never call a carrier, activation endpoint, or Android device.
begin;

do $test$
declare x text; p jsonb; rid uuid; r jsonb; before_count bigint;
begin
 foreach x in array array['##By: 619999991 #REF:1','#Internet iyo ku hadal#By: 619999991 #REF:1','#5699#By: 619999991 #REF:1','#619999992#619999993#By: 619999991 #REF:1','#619999992 619999993#By: 619999991 #REF:1'] loop
  p:=public.bank_parse_detail(x); if p->>'reason' is null or p->>'receiver' is not null then raise exception 'Invalid detail accepted'; end if;
 end loop;
 p:=public.bank_parse_detail('#EX:1#+252619999992#By: 0619999991 #REF:1');
 if p->>'receiver' is distinct from '619999992' or p->>'sender' is distinct from '619999991' or p->>'reason' is not null then raise exception 'Valid phone rejected'; end if;
 insert into public.pending_online_payments(sender_phone,receiver_phone,expected_amount,status) values('619999991','619999992',987654.32,'pending') returning id into rid;
 if public.bank_pending_decision('619999991','619999993',987654.32)->>'state' is distinct from 'unmatched' then raise exception 'Wrong recipient accepted'; end if;
 if public.bank_pending_decision('619999991','619999992',987654.31)->>'state' is distinct from 'unmatched' then raise exception 'Wrong amount accepted'; end if;
 if public.bank_pending_decision('619999991','619999992',987654.32)->>'payment_id' is distinct from rid::text then raise exception 'Exact pending not selected'; end if;
 -- An invalid bank receipt is staged twice; unique reference and the same intent prevent reprocessing.
 r:=public.salaam_accept_gateway_receipt(jsonb_build_object('AccNo','TEST-NO-DELIVERY','TranNo','TEST-BANK-ROLLBACK-'||gen_random_uuid(),'CustomerName','Synthetic test','TranAmt','987654.32','DrCr','CR','CurrencyCode','USD','Narration','#5699#By: 619999991 #REF:1'));
 if r->>'state' is distinct from 'unmatched' then raise exception 'Invalid receipt did not remain unmatched: %',r; end if;
 select count(*) into before_count from public.salaam_direct_topup_intents where bank_transaction_id=(r->>'receipt_id')::uuid;
 if before_count<>1 then raise exception 'Invalid receipt not staged'; end if;
 p:=public.salaam_stage_direct_topup((r->>'receipt_id')::uuid,null);
 if p->>'duplicate' is distinct from 'true' or p->>'state' is distinct from 'unmatched' then raise exception 'Replay not idempotent'; end if;
 if exists(select 1 from public.bank_transactions where id=(r->>'receipt_id')::uuid and (matched_order_id is not null or matched_payment_id is not null)) then raise exception 'Invalid receipt created order'; end if;
end $test$;

set local session_replication_role = replica;

do $test$
declare actor uuid; pkg uuid; amount numeric; bid uuid; oid uuid; other_id uuid; r jsonb; t text:='TEST-MANUAL-ROLLBACK-'||gen_random_uuid();
begin
 -- This test runs with transaction-local carrier/device triggers disabled and is rolled back.
 select id into actor from auth.users where public.is_admin(id) limit 1;
 if actor is null then raise exception 'No admin fixture'; end if;
 select d.id,d.selling_price into pkg,amount from public.data_packages_config d
 where public.bank_package_allowed('619999992',d.selling_price,d.id,d.provider_id) order by d.selling_price limit 1;
 if pkg is null then raise exception 'No eligible package fixture'; end if;
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,parsed_sender_phone,match_status)
 values(t,'TEST-NO-DELIVERY',amount,'CR','USD','#5699#By: 619999991 #REF:1','619999991','unmatched') returning id into bid;
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,parsed_sender_phone,match_status)
 values(t||'-wrong-price','TEST-NO-DELIVERY',amount+98765,'CR','USD','#5699#By: 619999991 #REF:1','619999991','unmatched') returning id into other_id;
 r:=public.bank_manual_create(other_id,'619999992',pkg,actor);
 if r->>'reason' is distinct from 'package_price_or_provider_mismatch' then raise exception 'Wrong package amount accepted %',r; end if;
 r:=public.bank_manual_create(bid,'619999992',pkg,actor);
 if r->>'state' is distinct from 'reserved' then raise exception 'Manual reserve failed %',r; end if;
 oid:=(r->>'order_id')::uuid;
 r:=public.bank_manual_create(bid,'619999993',pkg,actor);
 if r->>'state' is distinct from 'already_handled' or r->>'order_id' is distinct from oid::text then raise exception 'Duplicate manual order allowed %',r; end if;
 if (select count(*) from public.orders where tx_id='salaam:'||t)<>1 then raise exception 'Wrong number of orders'; end if;
 r:=public.bank_manual_finish(bid,oid,'Simulated queued/uncertain without sending');
 if r->>'state' is distinct from 'review' or (select match_status from public.bank_transactions where id=bid)<>'unmatched' then raise exception 'Unconfirmed payment removed from unmatched'; end if;
 update public.orders set delivery_status='delivered' where id=oid;
 r:=public.bank_manual_finish(bid,oid,'Simulated delivery confirmation');
 if r->>'state' is distinct from 'delivered' or (select match_status from public.bank_transactions where id=bid)<>'manual_matched' then raise exception 'Delivered receipt not resolved'; end if;
end $test$;

do $test$
declare pkg uuid; prov uuid; amount numeric; bid uuid; wrongid uuid; toid uuid; pid uuid; r jsonb; t text:='TEST-AUTO-ROLLBACK-'||gen_random_uuid();
begin
 select d.id,d.provider_id,d.selling_price into pkg,prov,amount from public.data_packages_config d where public.bank_package_allowed('619999992',d.selling_price,d.id,d.provider_id) order by d.selling_price limit 1;
 if pkg is null then raise exception 'No eligible package'; end if;
 insert into public.pending_online_payments(sender_phone,receiver_phone,expected_amount,package_id,provider_id,status) values('619999994','619999992',amount,pkg,prov,'pending') returning id into pid;
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t||'-wrong','TEST-NO-DELIVERY',amount,'CR','USD','#619999993#By: 619999994 #REF:1','unmatched',false) returning id into wrongid;
 r:=public.salaam_stage_direct_topup(wrongid,null);
 if r->>'state' is distinct from 'unmatched' or r->>'reason' is distinct from 'pending_receiver_or_amount_mismatch' then raise exception 'Wrong recipient staged %',r; end if;
 if (select matched_order_id from public.bank_transactions where id=wrongid) is not null then raise exception 'Wrong recipient created order'; end if;
 insert into public.bank_transactions(tran_no,acc_no,tran_amt,dr_cr,currency_code,narration,match_status,iftin_direct_gateway) values(t,'TEST-NO-DELIVERY',amount,'CR','USD','#619999992#By: 619999994 #REF:1','unmatched',false) returning id into bid;
 r:=public.salaam_stage_direct_topup(bid,null); if r->>'state' is distinct from 'ready' then raise exception 'Exact pending not ready %',r; end if;
 r:=public.salaam_create_direct_order(bid); if r->>'state' is distinct from 'created' then raise exception 'Exact pending order not created %',r; end if; toid:=(r->>'order_id')::uuid;
 if (select matched_payment_id from public.bank_transactions where id=bid) is distinct from pid or (select status from public.pending_online_payments where id=pid)<>'matched' then raise exception 'Exact pending not atomically linked'; end if;
 r:=public.salaam_create_direct_order(bid); if r->>'duplicate' is distinct from 'true' or r->>'order_id' is distinct from toid::text or (select count(*) from public.orders where tx_id='salaam:'||t)<>1 then raise exception 'Duplicate auto order allowed'; end if;
end $test$;

rollback;