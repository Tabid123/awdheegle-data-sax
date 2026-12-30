-- Direct bank payments use the sole valid recipient in bank narration, independently of pending online orders.
-- Preserve verified account, exact price/provider, duplicate reference, and legacy pending checks.
CREATE OR REPLACE FUNCTION public.salaam_stage_direct_topup(p_receipt_id uuid, p_verified_provider uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.bank_transactions%rowtype; i public.salaam_direct_topup_intents%rowtype; parsed jsonb; decision jsonb;
 receiver text; sender text; preview jsonb; why text; result_state text:='unmatched'; pkg uuid; prov uuid; pending uuid;
begin
 select * into b from public.bank_transactions where id=p_receipt_id for update;
 if not found then return jsonb_build_object('state','review','reason','receipt_not_found'); end if;
 select * into i from public.salaam_direct_topup_intents where bank_transaction_id=b.id;
 if found then return jsonb_build_object('state',i.state,'reason',i.reason,'duplicate',true); end if;
 if b.match_status is distinct from 'unmatched' or b.matched_payment_id is not null or b.matched_order_id is not null then return jsonb_build_object('state','review','reason','receipt_already_handled'); end if;
 if upper(coalesce(b.dr_cr,''))<>'CR' or upper(coalesce(b.currency_code,''))<>'USD' or b.tran_amt<=0 or b.tran_amt<>round(b.tran_amt,2) or nullif(btrim(b.acc_no),'') is null then return jsonb_build_object('state','review','reason','invalid_credit_receipt'); end if;
 parsed:=public.bank_parse_detail(b.narration); sender:=parsed->>'sender'; receiver:=parsed->>'receiver'; why:=parsed->>'reason';
 if why is null then
   if public.is_phone_blocked(receiver) or public.is_phone_blocked(sender) then why:='blocked_phone';
   elsif public.bank_reference_used(b.tran_no) then why:='reference_already_used';
   elsif b.iftin_direct_gateway is true then
     -- A verified direct bank receipt is its own order request. Never claim or depend on an unrelated pending online payment.
     preview:=public.salaam_bank_package_preview(receiver,b.tran_amt,p_verified_provider);
     if preview->>'state'='candidate' then pkg:=(preview->'package'->>'package_id')::uuid; prov:=(preview->'package'->>'provider_id')::uuid; result_state:='ready';
     else why:=coalesce(preview->>'reason','no_exact_package'); end if;
   else
     -- Legacy integration still requires an exact pending sender, receiver and amount.
     decision:=public.bank_pending_decision(sender,receiver,b.tran_amt);
     if decision->>'state'='unmatched' then why:=decision->>'reason';
     elsif decision->>'state'='match' then
       pkg:=(decision->>'package_id')::uuid; prov:=(decision->>'provider_id')::uuid; pending:=(decision->>'payment_id')::uuid;
       if (p_verified_provider is null or prov=p_verified_provider) and public.bank_package_allowed(receiver,b.tran_amt,pkg,prov) then result_state:='ready';
       else why:='pending_package_unavailable'; end if;
     else why:='no_pending_payment'; end if;
   end if;
 end if;
 update public.bank_transactions set parsed_sender_phone=sender,parsed_receiver_phone=receiver,match_notes=coalesce(why,'Validated bank receipt; awaiting dispatch'),processed_at=now() where id=b.id;
 insert into public.salaam_direct_topup_intents(bank_transaction_id,tran_no,receiver_phone,sender_phone,amount,package_id,provider_id,state,reason,pending_payment_id)
 values(b.id,b.tran_no,receiver,sender,b.tran_amt,pkg,prov,result_state,why,pending);
 return jsonb_build_object('state',result_state,'reason',why,'duplicate',false,'package_id',pkg);
end $function$;

CREATE OR REPLACE FUNCTION public.salaam_create_direct_order(p_receipt_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.bank_transactions%rowtype; i public.salaam_direct_topup_intents%rowtype; d public.data_packages_config%rowtype; preview jsonb; decision jsonb; oid uuid; claimed uuid;
begin
 if exists(select 1 from public.bank_transactions where id=p_receipt_id and iftin_direct_gateway is true) and not coalesce((select enabled from public.salaam_direct_settings where singleton),false) then return jsonb_build_object('state','disabled'); end if;
 if not exists(select 1 from public.bank_transactions receipt join public.salaam_verified_accounts a on a.account_no=receipt.acc_no where receipt.id=p_receipt_id and receipt.iftin_direct_gateway is true and receipt.created_at>=a.verified_at and a.enabled) and not exists(select 1 from public.bank_transactions where id=p_receipt_id and not coalesce(iftin_direct_gateway,false)) then return jsonb_build_object('state','review','reason','bank_account_not_verified'); end if;
 select * into b from public.bank_transactions where id=p_receipt_id for update;
 if not found then return jsonb_build_object('state','review','reason','receipt_not_found'); end if;
 select * into i from public.salaam_direct_topup_intents where bank_transaction_id=b.id for update;
 if not found then return jsonb_build_object('state','review','reason','intent_not_found'); end if;
 if i.order_id is not null then return jsonb_build_object('state','created','order_id',i.order_id,'duplicate',true); end if;
 if i.state<>'ready' or b.match_status is distinct from 'unmatched' or b.matched_order_id is not null or b.matched_payment_id is not null
 or upper(coalesce(b.dr_cr,''))<>'CR' or upper(coalesce(b.currency_code,''))<>'USD' or b.tran_amt is distinct from i.amount
 or i.receiver_phone is null or i.sender_phone is null or i.receiver_phone !~ '^[0-9]{9}$' or i.sender_phone !~ '^[0-9]{9}$'
 or public.is_phone_blocked(i.receiver_phone) or public.is_phone_blocked(i.sender_phone) then
 return jsonb_build_object('state','review','reason','receipt_not_eligible'); end if;

 if public.bank_parse_detail(b.narration)->>'reason' is not null
 or public.bank_parse_detail(b.narration)->>'sender' is distinct from i.sender_phone
 or public.bank_parse_detail(b.narration)->>'receiver' is distinct from i.receiver_phone then
   update public.bank_transactions set match_notes='invalid_narration' where id=b.id;
   update public.salaam_direct_topup_intents set state='unmatched',reason='invalid_narration' where bank_transaction_id=b.id;
   return jsonb_build_object('state','unmatched','reason','invalid_narration'); end if;
 perform pg_advisory_xact_lock(hashtextextended('bank:'||b.tran_no,0));
 if public.bank_reference_used(b.tran_no) then
  update public.bank_transactions set match_notes='reference_already_used' where id=b.id;
  return jsonb_build_object('state','review','reason','reference_already_used'); end if;
 if i.pending_payment_id is not null then
  decision:=public.bank_pending_decision(i.sender_phone,i.receiver_phone,i.amount);
  if decision->>'state' is distinct from 'match' or decision->>'payment_id' is distinct from i.pending_payment_id::text
     or decision->>'package_id' is distinct from i.package_id::text or decision->>'provider_id' is distinct from i.provider_id::text
     or not public.bank_package_allowed(i.receiver_phone,i.amount,i.package_id,i.provider_id) then
   update public.bank_transactions set match_notes='pending_changed_or_mismatched' where id=b.id;
   update public.salaam_direct_topup_intents set state='unmatched',reason='pending_changed_or_mismatched' where bank_transaction_id=b.id;
   return jsonb_build_object('state','unmatched','reason','pending_changed_or_mismatched'); end if;
  perform 1 from public.pending_online_payments where id=i.pending_payment_id and status='pending' and expected_amount=i.amount
    and public.bank_local_phone(sender_phone)=i.sender_phone and public.bank_local_phone(receiver_phone)=i.receiver_phone
    and package_id=i.package_id and provider_id=i.provider_id for update;
  if not found then return jsonb_build_object('state','review','reason','pending_already_claimed'); end if;
 else
  if not coalesce(b.iftin_direct_gateway,false) then
   update public.bank_transactions set match_notes='pending_requires_review' where id=b.id;
   update public.salaam_direct_topup_intents set state='unmatched',reason='pending_requires_review' where bank_transaction_id=b.id;
   return jsonb_build_object('state','unmatched','reason','pending_requires_review'); end if;
  preview:=public.salaam_bank_package_preview(i.receiver_phone,i.amount,i.provider_id);
  if preview->>'state' is distinct from 'candidate' or preview->'package'->>'package_id' is distinct from i.package_id::text then
   return jsonb_build_object('state','review','reason','package_changed_or_ambiguous'); end if;
 end if;
 select * into d from public.data_packages_config where id=i.package_id and provider_id=i.provider_id and is_active is true and selling_price=i.amount for share;
 if not found then return jsonb_build_object('state','review','reason','package_unavailable'); end if;
 insert into public.orders(customer_phone,sender_phone,receiver_phone,package_id,provider_id,package_name,data_amount,selling_price,amount,cost_price,payment_number,payment_source,status,payment_status,delivery_status,is_manual,is_offline,tx_id,payment_reference) values(i.sender_phone,i.sender_phone,i.receiver_phone,d.id,d.provider_id,d.package_name,d.data_amount,i.amount,i.amount,d.cost_price,b.acc_no,'Salaam Bank','processing','matched','pending',false,false,'salaam:'||b.tran_no,b.tran_no) returning id into oid;
 if oid is null then return jsonb_build_object('state','review','reason','order_insert_blocked'); end if;
 if i.pending_payment_id is not null then
  update public.pending_online_payments set status='matched',matched_at=now(),matched_order_id=oid where id=i.pending_payment_id and status='pending' returning id into claimed;
  if claimed is null then raise exception 'pending_already_claimed'; end if;
 end if;
 update public.bank_transactions set matched_payment_id=i.pending_payment_id,matched_order_id=oid,match_status='matched',match_notes='Direct Salaam payment; delivery not yet confirmed',processed_at=now() where id=b.id;
 update public.salaam_direct_topup_intents set order_id=oid where bank_transaction_id=b.id;
 return jsonb_build_object('state','created','order_id',oid,'duplicate',false);
end; $function$;

CREATE OR REPLACE FUNCTION public.bank_manual_create(p_id uuid, p_receiver text, p_package uuid, p_admin uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.bank_transactions%rowtype; d public.data_packages_config%rowtype; receiver text; sender text; oid uuid; pname text; decision jsonb; pending uuid; claimed uuid;
begin
 if p_admin is null or not public.is_admin(p_admin) then raise exception 'Unauthorized'; end if;
 select * into b from public.bank_transactions where id=p_id for update;
 if not found then return jsonb_build_object('state','review','reason','receipt_not_found'); end if;
 if b.matched_order_id is not null or b.matched_payment_id is not null or b.match_status not in ('unmatched','failed_parse') then return jsonb_build_object('state','already_handled','order_id',b.matched_order_id,'reason','receipt_already_handled'); end if;
 if upper(coalesce(b.dr_cr,''))<>'CR' or upper(coalesce(b.currency_code,''))<>'USD' or b.tran_amt<=0 or b.tran_amt<>round(b.tran_amt,2) then return jsonb_build_object('state','review','reason','invalid_credit_receipt'); end if;
 perform pg_advisory_xact_lock(hashtextextended('bank:'||b.tran_no,0));
 if public.bank_reference_used(b.tran_no) then return jsonb_build_object('state','review','reason','reference_already_used'); end if;
 receiver:=public.bank_local_phone(p_receiver);
 sender:=coalesce(public.bank_local_phone(b.parsed_sender_phone),public.bank_parse_detail(b.narration)->>'sender');
 if receiver is null or sender is null or public.is_phone_blocked(receiver) or public.is_phone_blocked(sender) then return jsonb_build_object('state','review','reason','invalid_or_blocked_phone'); end if;
 select * into d from public.data_packages_config where id=p_package for share;
 if not found or not public.bank_package_allowed(receiver,b.tran_amt,d.id,d.provider_id) then return jsonb_build_object('state','review','reason','package_price_or_provider_mismatch'); end if;
 select provider_name into pname from public.providers_config where id=d.provider_id and is_active for share;
 if pname is null then return jsonb_build_object('state','review','reason','provider_unavailable'); end if;
 -- Direct receipt manual fulfilment is independent of pending online payments.
 if not coalesce(b.iftin_direct_gateway,false) then decision:=public.bank_pending_decision(sender,receiver,b.tran_amt); end if;
 if decision->>'state'='match' then
  if decision->>'package_id' is distinct from d.id::text or decision->>'provider_id' is distinct from d.provider_id::text then return jsonb_build_object('state','review','reason','pending_package_mismatch'); end if;
  pending:=(decision->>'payment_id')::uuid;
  perform 1 from public.pending_online_payments where id=pending and status='pending' and expected_amount=b.tran_amt and public.bank_local_phone(sender_phone)=sender and public.bank_local_phone(receiver_phone)=receiver and package_id=d.id and provider_id=d.provider_id for update;
  if not found then return jsonb_build_object('state','review','reason','pending_already_claimed'); end if;
 elsif decision->>'reason'='ambiguous_pending_payments' then return jsonb_build_object('state','review','reason','ambiguous_pending_payments');
 end if;
 insert into public.orders(customer_phone,sender_phone,receiver_phone,package_id,provider_id,package_name,data_amount,selling_price,amount,cost_price,payment_number,payment_source,status,payment_status,delivery_status,is_manual,is_offline,tx_id,payment_reference) values(sender,sender,receiver,d.id,d.provider_id,d.package_name,d.data_amount,b.tran_amt,b.tran_amt,d.cost_price,b.acc_no,'Salaam Bank','processing','matched','pending',true,false,'salaam:'||b.tran_no,b.tran_no) returning id into oid;
 if oid is null then return jsonb_build_object('state','review','reason','order_insert_blocked'); end if;
 if pending is not null then
  update public.pending_online_payments set status='matched',matched_at=now(),matched_order_id=oid where id=pending and status='pending' returning id into claimed;
  if claimed is null then raise exception 'pending_already_claimed'; end if;
 end if;
 update public.bank_transactions set matched_payment_id=pending,matched_order_id=oid,match_status='unmatched',match_notes='Manual order reserved; awaiting delivery confirmation',processed_at=now() where id=b.id;
 -- Bind any original ready intent to this same order and permanently suppress automatic dispatch on replay.
 insert into public.salaam_direct_topup_intents(bank_transaction_id,tran_no,receiver_phone,sender_phone,amount,package_id,provider_id,state,reason,order_id,dispatch_state)
 values(b.id,b.tran_no,receiver,sender,b.tran_amt,d.id,d.provider_id,'review','manual_reserved',oid,'processing')
 on conflict(bank_transaction_id) do update set state='review',reason='manual_reserved',order_id=excluded.order_id,dispatch_state='processing',receiver_phone=excluded.receiver_phone,sender_phone=excluded.sender_phone,provider_id=excluded.provider_id,package_id=excluded.package_id;
 return jsonb_build_object('state','reserved','order_id',oid,'provider_name',pname,'receiver_phone',receiver);
end $function$;
