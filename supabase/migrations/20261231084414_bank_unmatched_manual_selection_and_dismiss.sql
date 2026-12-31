alter table public.bank_transactions drop constraint bank_transactions_match_status_check;
alter table public.bank_transactions add constraint bank_transactions_match_status_check check (match_status in ('unmatched','matched','manual_matched','ignored_debit','failed_parse','dismissed'));
create or replace function public.bank_dismiss_unmatched(p_id uuid)
returns boolean language plpgsql security invoker set search_path='' as $$
declare affected uuid;
begin
 if auth.uid() is null or public.is_admin(auth.uid()) is distinct from true then raise exception 'Unauthorized'; end if;
 update public.bank_transactions set match_status='dismissed',match_notes='Dismissed from unmatched by admin '||auth.uid()::text,processed_at=now()
 where id=p_id and match_status in ('unmatched','failed_parse') and matched_order_id is null and matched_payment_id is null returning id into affected;
 return affected is not null;
end $$;
revoke all on function public.bank_dismiss_unmatched(uuid) from public,anon,authenticated;
grant execute on function public.bank_dismiss_unmatched(uuid) to authenticated;
CREATE OR REPLACE FUNCTION public.bank_manual_create_selected(p_id uuid, p_receiver text, p_package uuid, p_admin uuid, p_selected_price numeric)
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
 if not found or p_selected_price is null or p_selected_price<=0 or d.selling_price is distinct from p_selected_price or not public.bank_package_allowed(receiver,d.selling_price,d.id,d.provider_id) then return jsonb_build_object('state','review','reason','package_price_or_provider_mismatch'); end if;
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
 insert into public.orders(customer_phone,sender_phone,receiver_phone,package_id,provider_id,package_name,data_amount,selling_price,amount,cost_price,payment_number,payment_source,status,payment_status,delivery_status,is_manual,is_offline,tx_id,payment_reference,delivery_notes) values(sender,sender,receiver,d.id,d.provider_id,d.package_name,d.data_amount,b.tran_amt,b.tran_amt,d.cost_price,b.acc_no,'Salaam Bank','processing','matched','pending',true,false,'salaam:'||b.tran_no,b.tran_no,case when d.selling_price<>b.tran_amt then 'Admin manual package selection: catalog '||d.selling_price||'; bank receipt '||b.tran_amt else null end) returning id into oid;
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
revoke all on function public.bank_manual_create_selected(uuid,text,uuid,uuid,numeric) from public,anon,authenticated;
grant execute on function public.bank_manual_create_selected(uuid,text,uuid,uuid,numeric) to service_role;