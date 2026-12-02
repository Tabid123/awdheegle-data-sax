-- Staged direct top-up request, isolated from live orders and delivery_queue.
-- Only an authenticated server workflow may call this function after routing.
create table public.salaam_direct_topup_intents (
 bank_transaction_id uuid primary key references public.bank_transactions(id),
 tran_no text not null unique,
 receiver_phone text,
 sender_phone text,
 amount numeric not null,
 package_id uuid references public.data_packages_config(id),
 provider_id uuid references public.providers_config(id),
 state text not null check(state in ('ready','unmatched','review')),
 reason text,
 created_at timestamptz not null default now()
);
alter table public.salaam_direct_topup_intents enable row level security;
revoke all on public.salaam_direct_topup_intents from public,anon,authenticated;
grant select,insert on public.salaam_direct_topup_intents to service_role;
create function public.salaam_stage_direct_topup(p_receipt_id uuid,p_verified_provider uuid default null)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare b public.bank_transactions%rowtype; i public.salaam_direct_topup_intents%rowtype;
 parts text[]; segment text; receiver text; sender text; n int:=0; preview jsonb; why text; result_state text:='unmatched'; pkg uuid; prov uuid;
begin
 select * into b from public.bank_transactions where id=p_receipt_id for update;
 if not found then return jsonb_build_object('state','review','reason','receipt_not_found'); end if;
 select * into i from public.salaam_direct_topup_intents where bank_transaction_id=b.id;
 if found then return jsonb_build_object('state',i.state,'reason',i.reason,'duplicate',true); end if;
 if b.match_status is distinct from 'unmatched' or b.matched_payment_id is not null or b.matched_order_id is not null then
 return jsonb_build_object('state','review','reason','receipt_already_handled'); end if;
 if upper(coalesce(b.dr_cr,''))<>'CR' or upper(coalesce(b.currency_code,''))<>'USD' or b.tran_amt<=0 or b.tran_amt<>round(b.tran_amt,2) or nullif(btrim(b.acc_no),'') is null then
 return jsonb_build_object('state','review','reason','invalid_credit_receipt'); end if;
 if length(coalesce(b.narration,''))<=4096 then
 parts:=regexp_match(b.narration,'^(.*)#\s*By\s*:\s*(\+?[0-9]{8,15})\s*(#REF\s*:\s*[0-9]+\s*)?$','i');
 end if;
 if parts is not null then
 sender:=parts[2];
 foreach segment in array string_to_array(parts[1],'#') loop
 if btrim(segment) ~ '^\+?[0-9]{8,15}$' then receiver:=btrim(segment); n:=n+1; end if;
 end loop;
 end if;
 if n<>1 then receiver:=null; why:='ambiguous_or_missing_receiver';
 elsif receiver !~ '^(\+?252|0)?[0-9]{9}$' or sender !~ '^(\+?252|0)?[0-9]{9}$' then why:='invalid_phone_format';
 else
 receiver:=right(receiver,9); sender:=right(sender,9);
 if public.is_phone_blocked(receiver) or public.is_phone_blocked(sender) then why:='blocked_phone';
 else
 preview:=public.salaam_bank_package_preview(receiver,b.tran_amt,p_verified_provider);
 if preview->>'state'='candidate' then
 pkg:=(preview->'package'->>'package_id')::uuid; prov:=(preview->'package'->>'provider_id')::uuid; result_state:='ready';
 else why:=coalesce(preview->>'reason','no_exact_package'); end if;
 end if;
 end if;
 insert into public.salaam_direct_topup_intents(bank_transaction_id,tran_no,receiver_phone,sender_phone,amount,package_id,provider_id,state,reason)
 values(b.id,b.tran_no,receiver,sender,b.tran_amt,pkg,prov,result_state,why);
 return jsonb_build_object('state',result_state,'reason',why,'duplicate',false,'package_id',pkg);
end; $$;
revoke all on function public.salaam_stage_direct_topup(uuid,uuid) from public,anon,authenticated;
grant execute on function public.salaam_stage_direct_topup(uuid,uuid) to service_role;
