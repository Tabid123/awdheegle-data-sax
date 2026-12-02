-- Read-only preflight for direct Salaam payments. Never dispatches a bundle.
-- Najax requires an independently verified provider; short / restricted numbers are held.
create function public.salaam_bank_package_preview(p_receiver text,p_amount numeric,p_provider_id uuid default null)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare phone text; matches jsonb; n int;
begin
 if p_receiver is null or p_receiver !~ '^(\+?252|0)?[0-9]{9}$' or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) then
 return jsonb_build_object('state','unmatched','reason','invalid_phone_or_amount'); end if;
 phone:=right(p_receiver,9);
 
 select coalesce(jsonb_agg(jsonb_build_object('package_id',d.id,'provider_id',p.id,'provider_name',p.provider_name,'package_name',d.package_name,'price',d.selling_price)),'[]'::jsonb),count(*) into matches,n
 from public.data_packages_config d join public.providers_config p on p.id=d.provider_id
 where d.is_active is true and p.is_active is true and coalesce(d.is_discovery_root,false)=false
 and d.selling_price=p_amount and d.cost_price is not null and d.cost_price>0
 and exists(select 1 from unnest(p.phone_prefixes) x where x ~ '^[0-9]{2,9}$' and left(phone,length(x))=x)
and (p_provider_id is null or p.id=p_provider_id)
and coalesce(d.is_ussd_only,false)=false
and (d.allowed_phone_lengths is null or 9=any(d.allowed_phone_lengths))
and (d.allowed_phone_prefixes is null or exists(select 1 from unnest(d.allowed_phone_prefixes) x where x ~ '^[0-9]{2,9}$' and left(phone,length(x))=x));
 if n<>1 then return jsonb_build_object('state','unmatched','reason',case when n=0 then 'no_exact_package' else 'ambiguous_packages' end,'candidate_count',n); end if;
 return jsonb_build_object('state','candidate','receiver',phone,'package',matches->0);
end; $$;
revoke all on function public.salaam_bank_package_preview(text,numeric,uuid) from public,anon,authenticated;
grant execute on function public.salaam_bank_package_preview(text,numeric,uuid) to service_role;
