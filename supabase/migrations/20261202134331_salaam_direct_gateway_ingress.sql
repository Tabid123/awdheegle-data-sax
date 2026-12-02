-- Dedicated, atomic receipt ingress for Iftin's verified direct-payment gateway.
alter table public.bank_transactions add column iftin_direct_gateway boolean not null default false;
create function public.salaam_accept_gateway_receipt(p_payload jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare b public.bank_transactions%rowtype; a numeric; r jsonb; t text; acct text; direction text;
begin
 if jsonb_typeof(p_payload) is distinct from 'object' or jsonb_typeof(p_payload->'AccNo') is distinct from 'string' or jsonb_typeof(p_payload->'TranNo') is distinct from 'string' or jsonb_typeof(p_payload->'CustomerName') is distinct from 'string' or length(p_payload->>'CustomerName') not between 1 and 200 then
 return jsonb_build_object('state','review','reason','invalid_contract'); end if;
 t:=p_payload->>'TranNo'; acct:=p_payload->>'AccNo'; direction:=upper(coalesce(p_payload->>'DrCr',''));
 if acct !~ '^[A-Za-z0-9-]{1,80}$' or length(t) not between 1 and 120 or coalesce(p_payload->>'TranAmt','') !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$' or upper(coalesce(p_payload->>'CurrencyCode',''))<>'USD' or direction not in ('CR','DR') then return jsonb_build_object('state','review','reason','invalid_contract'); end if;
 a:=(p_payload->>'TranAmt')::numeric;
 if a<=0 then return jsonb_build_object('state','review','reason','invalid_amount'); end if;
 insert into public.bank_transactions(tran_no,acc_no,customer_name,tran_amt,dr_cr,currency_code,narration,uti,tran_date,tran_type,raw_payload,match_status,iftin_direct_gateway)
 values(t,acct,p_payload->>'CustomerName',a,direction,'USD',p_payload->>'Narration',p_payload->>'UTI',p_payload->>'TranDate',p_payload->>'TranType',p_payload,case when direction='DR' then 'ignored_debit' else 'unmatched' end,true)
 on conflict(tran_no) do nothing;
 select * into b from public.bank_transactions where tran_no=t for update;
 if not found or not b.iftin_direct_gateway or b.raw_payload is distinct from p_payload then return jsonb_build_object('state','review','reason','conflicting_or_legacy_receipt'); end if;
 if direction='DR' then return jsonb_build_object('state','ignored','receipt_id',b.id); end if;
 r:=public.salaam_stage_direct_topup(b.id,null);
 return r||jsonb_build_object('receipt_id',b.id);
end; $$;
revoke all on function public.salaam_accept_gateway_receipt(jsonb) from public,anon,authenticated;
grant execute on function public.salaam_accept_gateway_receipt(jsonb) to service_role;
