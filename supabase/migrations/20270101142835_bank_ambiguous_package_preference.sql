-- Explicit admin choice for otherwise ambiguous direct bank purchases.
alter table public.data_packages_config add column bank_auto_preferred boolean not null default false;
create unique index data_packages_one_bank_preference_per_price on public.data_packages_config(provider_id,selling_price) where bank_auto_preferred;
create or replace function public.salaam_bank_package_preview(p_receiver text,p_amount numeric,p_provider_id uuid default null)
returns jsonb language plpgsql stable set search_path='' as $$
declare phone text; matches jsonb; n int; provider_count int; preferred_count int; preferred jsonb;
begin
 phone:=public.bank_local_phone(p_receiver);
 if phone is null or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) then
   return jsonb_build_object('state','unmatched','reason','invalid_phone_or_amount');
 end if;
 select coalesce(jsonb_agg(candidate order by package_id),'[]'::jsonb),count(*),count(distinct provider_id),
 count(*) filter(where bank_auto_preferred), (jsonb_agg(candidate order by package_id) filter(where bank_auto_preferred))->0
 into matches,n,provider_count,preferred_count,preferred
 from (
   select d.id as package_id,p.id as provider_id,d.bank_auto_preferred,
   jsonb_build_object('package_id',d.id,'provider_id',p.id,'provider_name',p.provider_name,'package_name',d.package_name,'price',d.selling_price) as candidate
   from public.data_packages_config d join public.providers_config p on p.id=d.provider_id
   where (p_provider_id is null or p.id=p_provider_id) and public.bank_package_allowed(phone,p_amount,d.id,p.id)
 ) q;
 if n=1 then return jsonb_build_object('state','candidate','receiver',phone,'package',matches->0); end if;
 -- Do not infer a provider or choose a package when different networks or no explicit preference match.
 if n>1 and provider_count=1 and preferred_count=1 then
   return jsonb_build_object('state','candidate','receiver',phone,'package',preferred,'selection','admin_bank_preference');
 end if;
 return jsonb_build_object('state','unmatched','reason',case when n=0 then 'no_exact_package' else 'ambiguous_packages' end,'candidate_count',n);
end $$;
