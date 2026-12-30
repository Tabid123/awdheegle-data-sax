
create or replace function public.bank_local_phone(p text) returns text language sql immutable set search_path='' as $$
 select case when btrim(coalesce(p,'')) ~ '^(\+?252|0)?[0-9]{9}$' then right(btrim(p),9) end
$$;
create or replace function public.bank_parse_detail(p_narration text) returns jsonb language plpgsql immutable set search_path='' as $$
declare parts text[]; segment text; receiver text; sender text; n integer:=0; bad boolean:=false;
begin
 if length(coalesce(p_narration,''))>4096 then return jsonb_build_object('sender',null,'receiver',null,'reason','invalid_narration'); end if;
 parts:=regexp_match(coalesce(p_narration,''),'^(.*)#\s*By\s*:\s*((?:\+?252|0)?[0-9]{9})\s*(#REF\s*:\s*[0-9]+\s*)?$','i');
 if parts is null then return jsonb_build_object('sender',null,'receiver',null,'reason','invalid_narration'); end if;
 sender:=public.bank_local_phone(parts[2]);
 foreach segment in array string_to_array(parts[1],'#') loop
   segment:=btrim(segment);
   if segment='' or segment ~* '^EX\s*:\s*[0-9]+$' then continue; end if;
   if public.bank_local_phone(segment) is not null then n:=n+1; receiver:=public.bank_local_phone(segment);
   else bad:=true; end if;
 end loop;
 if n<>1 or bad then return jsonb_build_object('sender',sender,'receiver',null,'reason','ambiguous_or_missing_receiver'); end if;
 return jsonb_build_object('sender',sender,'receiver',receiver,'reason',null);
end $$;
create or replace function public.bank_ref_key(p text) returns text language sql immutable set search_path='' as $$
 select nullif(regexp_replace(btrim(coalesce(p,'')),'^salaam:','','i'),'')
$$;
create or replace function public.bank_pending_decision(p_sender text,p_receiver text,p_amount numeric)
returns jsonb language plpgsql stable set search_path='' as $$
declare hits int; all_hits int; picked public.pending_online_payments%rowtype;
begin
 select count(*),count(*) filter (where public.bank_local_phone(receiver_phone)=p_receiver and expected_amount=p_amount)
 into all_hits,hits from public.pending_online_payments
 where status='pending' and created_at>=now()-interval '48 hours' and public.bank_local_phone(sender_phone)=p_sender;
 if all_hits=0 then return jsonb_build_object('state','none'); end if;
 if hits<>1 then return jsonb_build_object('state','unmatched','reason',case when hits=0 then 'pending_receiver_or_amount_mismatch' else 'ambiguous_pending_payments' end); end if;
 select * into picked from public.pending_online_payments
 where status='pending' and created_at>=now()-interval '48 hours' and public.bank_local_phone(sender_phone)=p_sender
 and public.bank_local_phone(receiver_phone)=p_receiver and expected_amount=p_amount;
 return jsonb_build_object('state','match','payment_id',picked.id,'package_id',picked.package_id,'provider_id',picked.provider_id);
end $$;
alter table public.salaam_direct_topup_intents add column if not exists pending_payment_id uuid references public.pending_online_payments(id);

create or replace function public.bank_package_allowed(p_receiver text,p_amount numeric,p_package uuid,p_provider uuid)
returns boolean language sql stable set search_path='' as $$
select exists(select 1 from public.data_packages_config d join public.providers_config p on p.id=d.provider_id
 where d.id=p_package and p.id=p_provider and d.is_active is true and p.is_active is true and coalesce(d.is_discovery_root,false)=false
 and d.selling_price=p_amount and d.cost_price>0 and public.bank_local_phone(p_receiver) is not null
 and exists(select 1 from unnest(p.phone_prefixes) x where x ~ '^[0-9]{2,9}$' and left(p_receiver,length(x))=x)
 and not coalesce(d.is_ussd_only,false) and (d.allowed_phone_lengths is null or 9=any(d.allowed_phone_lengths))
 and (d.allowed_phone_prefixes is null or exists(select 1 from unnest(d.allowed_phone_prefixes) x where x ~ '^[0-9]{2,9}$' and left(p_receiver,length(x))=x)))
$$;
create or replace function public.bank_reference_used(p_tran text) returns boolean language sql stable set search_path='' as $$
select exists(select 1 from public.orders where tx_id in (p_tran,'salaam:'||p_tran))
 or exists(select 1 from public.payment_receipts where (tx_id in (p_tran,'salaam:'||p_tran) or reference in (p_tran,'salaam:'||p_tran)) and (matched_order_id is not null or status in ('matched','processing')))
$$;

create or replace function public.salaam_stage_direct_topup(p_receipt_id uuid,p_verified_provider uuid default null)
returns jsonb language plpgsql set search_path='' as $$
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
   else
     decision:=public.bank_pending_decision(sender,receiver,b.tran_amt);
     if decision->>'state'='unmatched' then why:=decision->>'reason';
     elsif decision->>'state'='match' then
       pkg:=(decision->>'package_id')::uuid; prov:=(decision->>'provider_id')::uuid; pending:=(decision->>'payment_id')::uuid;
       if (p_verified_provider is null or prov=p_verified_provider) and public.bank_package_allowed(receiver,b.tran_amt,pkg,prov) then result_state:='ready';
       else why:='pending_package_unavailable'; end if;
     elsif b.iftin_direct_gateway is true then
       preview:=public.salaam_bank_package_preview(receiver,b.tran_amt,p_verified_provider);
       if preview->>'state'='candidate' then pkg:=(preview->'package'->>'package_id')::uuid; prov:=(preview->'package'->>'provider_id')::uuid; result_state:='ready';
       else why:=coalesce(preview->>'reason','no_exact_package'); end if;
     else why:='no_pending_payment'; end if;
   end if;
 end if;
 update public.bank_transactions set parsed_sender_phone=sender,parsed_receiver_phone=receiver,match_notes=coalesce(why,'Validated bank receipt; awaiting dispatch'),processed_at=now() where id=b.id;
 insert into public.salaam_direct_topup_intents(bank_transaction_id,tran_no,receiver_phone,sender_phone,amount,package_id,provider_id,state,reason,pending_payment_id)
 values(b.id,b.tran_no,receiver,sender,b.tran_amt,pkg,prov,result_state,why,pending);
 return jsonb_build_object('state',result_state,'reason',why,'duplicate',false,'package_id',pkg);
end $$;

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
 decision:=public.bank_pending_decision(i.sender_phone,i.receiver_phone,i.amount);
 if i.pending_payment_id is not null then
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
  if not coalesce(b.iftin_direct_gateway,false) or decision->>'state' is distinct from 'none' then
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
end; $function$
;
CREATE OR REPLACE FUNCTION public.salaam_claim_direct_dispatch(p_receipt_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare i public.salaam_direct_topup_intents%rowtype; o public.orders%rowtype; pname text; attempt uuid;
begin
 if exists(select 1 from public.bank_transactions where id=p_receipt_id and iftin_direct_gateway is true) and not coalesce((select enabled from public.salaam_direct_settings where singleton),false) then return jsonb_build_object('state','disabled'); end if;
 if not exists(select 1 from public.bank_transactions receipt join public.salaam_verified_accounts a on a.account_no=receipt.acc_no where receipt.id=p_receipt_id and receipt.iftin_direct_gateway is true and receipt.created_at>=a.verified_at and a.enabled) and not exists(select 1 from public.bank_transactions b join public.salaam_direct_topup_intents i on i.bank_transaction_id=b.id where b.id=p_receipt_id and not coalesce(b.iftin_direct_gateway,false) and i.pending_payment_id is not null and b.matched_payment_id=i.pending_payment_id) then return jsonb_build_object('state','review','reason','bank_account_not_verified'); end if;
 select * into i from public.salaam_direct_topup_intents where bank_transaction_id=p_receipt_id for update;
 if not found or i.order_id is null then return jsonb_build_object('state','review','reason','missing_order'); end if;
 if i.dispatch_state<>'not_started' then return jsonb_build_object('state',i.dispatch_state,'duplicate',true); end if;
 select * into o from public.orders where id=i.order_id for share;
 if not found or o.package_id is distinct from i.package_id or o.provider_id is distinct from i.provider_id or o.receiver_phone is distinct from i.receiver_phone or o.delivery_status is distinct from 'pending' or o.status::text in ('cancelled','failed','refunded') then return jsonb_build_object('state','review','reason','order_changed'); end if;
 if exists(select 1 from public.delivery_queue where order_id=o.id) then return jsonb_build_object('state','review','reason','existing_delivery'); end if;
 select provider_name into pname from public.providers_config where id=i.provider_id and is_active is true;
 if pname is null or public.is_phone_blocked(i.receiver_phone) then return jsonb_build_object('state','review','reason','provider_or_phone_unavailable'); end if;
 attempt:=gen_random_uuid();
 update public.salaam_direct_topup_intents set dispatch_state='processing',dispatch_attempt=attempt where bank_transaction_id=p_receipt_id;
 return jsonb_build_object('state','processing','attempt_id',attempt,'order_id',o.id,'provider_name',pname,'receiver_phone',i.receiver_phone);
end; $function$
;

revoke execute on function public.bank_local_phone(text),public.bank_parse_detail(text),public.bank_ref_key(text),public.bank_pending_decision(text,text,numeric) from public,anon,authenticated;
grant execute on function public.bank_local_phone(text),public.bank_parse_detail(text),public.bank_ref_key(text),public.bank_pending_decision(text,text,numeric) to service_role;

revoke execute on function public.bank_package_allowed(text,numeric,uuid,uuid),public.bank_reference_used(text) from public,anon,authenticated;
grant execute on function public.bank_package_allowed(text,numeric,uuid,uuid),public.bank_reference_used(text) to service_role;

create or replace function public.bank_manual_create(p_id uuid,p_receiver text,p_package uuid,p_admin uuid)
returns jsonb language plpgsql set search_path='' as $$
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
 decision:=public.bank_pending_decision(sender,receiver,b.tran_amt);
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
end $$;
create or replace function public.bank_manual_finish(p_id uuid,p_order uuid,p_note text)
returns jsonb language plpgsql set search_path='' as $$
declare delivered boolean; queued boolean;
begin
 select o.delivery_status='delivered' into delivered from public.orders o where o.id=p_order;
 select exists(select 1 from public.delivery_queue q where q.order_id=p_order and q.status in ('pending','queued','processing','completed','awaiting_sms')) into queued;
 update public.bank_transactions set match_status=case when delivered is true or match_status='manual_matched' then 'manual_matched' else 'unmatched' end,
 match_notes=case when delivered is true then 'Manual delivery confirmed' else left(coalesce(p_note,'Manual delivery uncertain; review existing order'),200) end,processed_at=now()
 where id=p_id and matched_order_id=p_order and match_status in ('unmatched','manual_matched');
 update public.salaam_direct_topup_intents set dispatch_state=case when queued or delivered then 'queued' else 'review' end,dispatch_note=left(coalesce(p_note,''),200) where bank_transaction_id=p_id and order_id=p_order and reason='manual_reserved';
 return jsonb_build_object('state',case when delivered then 'delivered' when queued then 'queued' else 'review' end,'order_id',p_order);
end $$;
create or replace function public.bank_manual_delivery_confirmed() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.delivery_status='delivered' and old.delivery_status is distinct from 'delivered' and new.is_manual is true and new.payment_source='Salaam Bank' then
  update public.bank_transactions b set match_status='manual_matched',match_notes='Manual delivery confirmed',processed_at=now()
  where b.matched_order_id=new.id and b.match_status='unmatched' and exists(select 1 from public.salaam_direct_topup_intents i where i.bank_transaction_id=b.id and i.order_id=new.id and i.reason='manual_reserved');
 end if;
 return new;
end $$;
drop trigger if exists bank_manual_delivery_confirmed on public.orders;
create trigger bank_manual_delivery_confirmed after update of delivery_status on public.orders for each row execute function public.bank_manual_delivery_confirmed();
create or replace function public.bank_unmatched_snapshot(p_start timestamptz default null,p_end timestamptz default null,p_count_only boolean default false)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare total bigint; smsc bigint; bankc bigint; bankrows jsonb:='[]'::jsonb; duplicateids jsonb:='[]'::jsonb;
begin
 if not public.is_admin(auth.uid()) then raise exception 'Unauthorized'; end if;
 select count(*) into bankc from public.bank_transactions b where b.match_status in ('unmatched','failed_parse') and (p_start is null or b.created_at>=p_start) and (p_end is null or b.created_at<p_end);
 select count(*) into smsc from public.payment_receipts r where r.status='unmatched' and (p_start is null or r.created_at>=p_start) and (p_end is null or r.created_at<p_end)
 and not exists(select 1 from public.bank_transactions b where (public.bank_ref_key(r.tx_id)=b.tran_no or public.bank_ref_key(r.reference)=b.tran_no) and upper(coalesce(b.dr_cr,''))='CR' and upper(coalesce(b.currency_code,''))='USD');
 if not p_count_only then
 select coalesce(jsonb_agg(jsonb_build_object('id',b.id,'tran_no',b.tran_no,'amount',b.tran_amt,'sender_phone',coalesce(b.parsed_sender_phone,public.bank_parse_detail(b.narration)->>'sender'),'receiver_phone',coalesce(b.parsed_receiver_phone,public.bank_parse_detail(b.narration)->>'receiver'),'narration',b.narration,'created_at',b.created_at,'reason',coalesce(b.match_notes,public.bank_parse_detail(b.narration)->>'reason','unmatched_receipt'),'matched_order_id',b.matched_order_id,'matched_payment_id',b.matched_payment_id) order by b.created_at desc),'[]'::jsonb)
 into bankrows from public.bank_transactions b where b.match_status in ('unmatched','failed_parse') and (p_start is null or b.created_at>=p_start) and (p_end is null or b.created_at<p_end);
 select coalesce(jsonb_agg(r.id),'[]'::jsonb) into duplicateids from public.payment_receipts r where r.status='unmatched' and exists(select 1 from public.bank_transactions b where (public.bank_ref_key(r.tx_id)=b.tran_no or public.bank_ref_key(r.reference)=b.tran_no) and upper(coalesce(b.dr_cr,''))='CR' and upper(coalesce(b.currency_code,''))='USD');
 end if;
 return jsonb_build_object('total',bankc+smsc,'bank_count',bankc,'sms_count',smsc,'bank',bankrows,'duplicate_sms_ids',duplicateids);
end $$;
revoke execute on function public.bank_manual_create(uuid,text,uuid,uuid),public.bank_manual_finish(uuid,uuid,text),public.bank_manual_delivery_confirmed() from public,anon,authenticated;
grant execute on function public.bank_manual_create(uuid,text,uuid,uuid),public.bank_manual_finish(uuid,uuid,text) to service_role;
revoke execute on function public.bank_unmatched_snapshot(timestamptz,timestamptz,boolean) from public,anon;
grant execute on function public.bank_unmatched_snapshot(timestamptz,timestamptz,boolean),public.bank_ref_key(text),public.bank_parse_detail(text),public.bank_local_phone(text) to authenticated;

-- Preserve all historic rows; enrich only the unresolved receipts with missing display metadata.
update public.bank_transactions b set
 parsed_sender_phone=coalesce(b.parsed_sender_phone,public.bank_parse_detail(b.narration)->>'sender'),
 parsed_receiver_phone=coalesce(b.parsed_receiver_phone,public.bank_parse_detail(b.narration)->>'receiver'),
 match_notes=coalesce(b.match_notes,i.reason,public.bank_parse_detail(b.narration)->>'reason','unmatched_receipt')
 from public.salaam_direct_topup_intents i
 where i.bank_transaction_id=b.id and b.match_status in ('unmatched','failed_parse') and b.matched_order_id is null and b.matched_payment_id is null
 and (b.parsed_sender_phone is null or b.match_notes is null);
