
-- Serialize bank-reference order creation across SMS and bank paths.
-- No existing order is modified; unrelated tx_id behavior stays unchanged.
create or replace function public.bank_order_reference_guard() returns trigger
language plpgsql security definer set search_path='' as $$
declare k text;
begin
 if new.tx_id is null or btrim(new.tx_id)='' then return new; end if;
 if tg_op='UPDATE' and new.tx_id is not distinct from old.tx_id then return new; end if;
 k:=public.bank_ref_key(new.tx_id);
 if k is null then return new; end if;
 perform pg_advisory_xact_lock(hashtextextended('bank:'||k,0));
 if (new.tx_id like 'salaam:%' or exists(select 1 from public.bank_transactions b where b.tran_no=k and upper(coalesce(b.dr_cr,''))='CR' and upper(coalesce(b.currency_code,''))='USD'))
 and exists(select 1 from public.orders o where o.id is distinct from new.id and o.tx_id in (k,'salaam:'||k)) then
    raise exception 'Bank reference already used' using errcode='23505';
 end if;
 return new;
end $$;
revoke execute on function public.bank_order_reference_guard() from public,anon,authenticated;
drop trigger if exists bank_order_reference_guard on public.orders;
create trigger bank_order_reference_guard before insert or update of tx_id on public.orders for each row execute function public.bank_order_reference_guard();
