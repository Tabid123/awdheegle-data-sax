-- Atomic direct order creation. Explicit cutover flag stays disabled.
create table public.salaam_direct_settings (
 singleton boolean primary key default true check(singleton),
 enabled boolean not null default false
);
insert into public.salaam_direct_settings(singleton,enabled) values(true,false);
alter table public.salaam_direct_settings enable row level security;
revoke all on public.salaam_direct_settings from public,anon,authenticated,service_role;
grant select on public.salaam_direct_settings to service_role;
alter table public.salaam_direct_topup_intents add column order_id uuid unique references public.orders(id),
add column dispatch_state text not null default 'not_started' check(dispatch_state in ('not_started','processing','queued','review')),
add column dispatch_attempt uuid,
add column dispatch_note text;
grant update(order_id,dispatch_state,dispatch_attempt,dispatch_note) on public.salaam_direct_topup_intents to service_role;
create function public.salaam_create_direct_order(p_receipt_id uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare b public.bank_transactions%rowtype; i public.salaam_direct_topup_intents%rowtype; d public.data_packages_config%rowtype; preview jsonb; oid uuid;
begin
 if not coalesce((select enabled from public.salaam_direct_settings where singleton),false) then return jsonb_build_object('state','disabled'); end if;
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
 preview:=public.salaam_bank_package_preview(i.receiver_phone,i.amount,i.provider_id);
 if preview->>'state' is distinct from 'candidate' or preview->'package'->>'package_id' is distinct from i.package_id::text then
 return jsonb_build_object('state','review','reason','package_changed_or_ambiguous'); end if;
 select * into d from public.data_packages_config where id=i.package_id and provider_id=i.provider_id and is_active is true and selling_price=i.amount for share;
 if not found then return jsonb_build_object('state','review','reason','package_unavailable'); end if;
 insert into public.orders(customer_phone,sender_phone,receiver_phone,package_id,provider_id,package_name,data_amount,selling_price,amount,cost_price,payment_number,payment_source,status,payment_status,delivery_status,is_manual,is_offline,tx_id,payment_reference) values(i.sender_phone,i.sender_phone,i.receiver_phone,d.id,d.provider_id,d.package_name,d.data_amount,i.amount,i.amount,d.cost_price,b.acc_no,'Salaam Bank','processing','matched','pending',false,false,'salaam:'||b.tran_no,b.tran_no) returning id into oid;
 if oid is null then return jsonb_build_object('state','review','reason','order_insert_blocked'); end if;
 update public.bank_transactions set matched_order_id=oid,match_status='matched',match_notes='Direct Salaam payment; delivery not yet confirmed',processed_at=now() where id=b.id;
 update public.salaam_direct_topup_intents set order_id=oid where bank_transaction_id=b.id;
 return jsonb_build_object('state','created','order_id',oid,'duplicate',false);
end; $$;
revoke all on function public.salaam_create_direct_order(uuid) from public,anon,authenticated;
grant execute on function public.salaam_create_direct_order(uuid) to service_role;
create function public.salaam_claim_direct_dispatch(p_receipt_id uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare i public.salaam_direct_topup_intents%rowtype; o public.orders%rowtype; pname text; attempt uuid;
begin
 if not coalesce((select enabled from public.salaam_direct_settings where singleton),false) then return jsonb_build_object('state','disabled'); end if;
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
end; $$;
revoke all on function public.salaam_claim_direct_dispatch(uuid) from public,anon,authenticated;
grant execute on function public.salaam_claim_direct_dispatch(uuid) to service_role;
create function public.salaam_finish_direct_dispatch(p_receipt_id uuid,p_attempt uuid,p_note text)
returns text language plpgsql security invoker set search_path='' as $$
declare i public.salaam_direct_topup_intents%rowtype; next_state text;
begin
 select * into i from public.salaam_direct_topup_intents where bank_transaction_id=p_receipt_id for update;
 if not found or i.dispatch_state<>'processing' or i.dispatch_attempt is distinct from p_attempt or p_attempt is null then return 'review'; end if;
 -- A queue entry confirms acceptance, not delivery. Never retry an ambiguous dispatch.
 next_state:=case when exists(select 1 from public.delivery_queue where order_id=i.order_id and status in ('pending','queued','processing','completed','awaiting_sms')) then 'queued' else 'review' end;
 update public.salaam_direct_topup_intents set dispatch_state=next_state,dispatch_note=left(coalesce(p_note,''),200) where bank_transaction_id=p_receipt_id;
 return next_state;
end; $$;
revoke all on function public.salaam_finish_direct_dispatch(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.salaam_finish_direct_dispatch(uuid,uuid,text) to service_role;
