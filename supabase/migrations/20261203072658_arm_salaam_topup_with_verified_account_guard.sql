CREATE TABLE public.salaam_verified_accounts (
 account_no text PRIMARY KEY CHECK (account_no ~ '^[A-Za-z0-9-]{1,80}$'),
 verified_at timestamptz NOT NULL DEFAULT now(),
 enabled boolean NOT NULL DEFAULT false
);
ALTER TABLE public.salaam_verified_accounts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.salaam_verified_accounts FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.salaam_verified_accounts TO service_role;
CREATE OR REPLACE FUNCTION public.salaam_claim_direct_dispatch(p_receipt_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare i public.salaam_direct_topup_intents%rowtype; o public.orders%rowtype; pname text; attempt uuid;
begin
 if not coalesce((select enabled from public.salaam_direct_settings where singleton),false) then return jsonb_build_object('state','disabled'); end if;
 if not exists(select 1 from public.bank_transactions b join public.salaam_verified_accounts a on a.account_no=b.acc_no where b.id=p_receipt_id and b.iftin_direct_gateway is true and b.created_at>=a.verified_at and a.enabled) then return jsonb_build_object('state','review','reason','bank_account_not_verified'); end if;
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
CREATE OR REPLACE FUNCTION public.salaam_create_direct_order(p_receipt_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare b public.bank_transactions%rowtype; i public.salaam_direct_topup_intents%rowtype; d public.data_packages_config%rowtype; preview jsonb; oid uuid;
begin
 if not coalesce((select enabled from public.salaam_direct_settings where singleton),false) then return jsonb_build_object('state','disabled'); end if;
 if not exists(select 1 from public.bank_transactions b join public.salaam_verified_accounts a on a.account_no=b.acc_no where b.id=p_receipt_id and b.iftin_direct_gateway is true and b.created_at>=a.verified_at and a.enabled) then return jsonb_build_object('state','review','reason','bank_account_not_verified'); end if;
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
end; $function$
;

REVOKE ALL ON FUNCTION public.salaam_create_direct_order(uuid),public.salaam_claim_direct_dispatch(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.salaam_create_direct_order(uuid),public.salaam_claim_direct_dispatch(uuid) TO service_role;
UPDATE public.salaam_direct_settings SET enabled=true WHERE singleton;
