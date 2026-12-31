-- Preserve original delivery and payment; a manual resend is a separate zero-revenue fulfillment.
alter table public.orders add column resend_of_order_id uuid references public.orders(id) on delete restrict;
create index orders_resend_of_order_idx on public.orders(resend_of_order_id) where resend_of_order_id is not null;

create or replace function public.admin_reserve_order_resend(p_order_id uuid,p_receiver text,p_request_id uuid,p_admin uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare original public.orders%rowtype; pkg public.data_packages_config%rowtype; provider text; root_id uuid; receiver text; sender text; created_id uuid; existing public.orders%rowtype;
begin
 if p_admin is null or public.is_admin(p_admin) is distinct from true then raise exception 'Unauthorized'; end if;
 if p_request_id is null or p_order_id is null then return jsonb_build_object('state','rejected','reason','invalid_request'); end if;
 select * into original from public.orders where id=p_order_id;
 if not found then return jsonb_build_object('state','rejected','reason','order_not_found'); end if;
 root_id:=coalesce(original.resend_of_order_id,original.id);
 perform pg_advisory_xact_lock(hashtextextended('admin-resend:'||root_id::text,0));
 select * into original from public.orders where id=p_order_id for update;
 if not found then return jsonb_build_object('state','rejected','reason','order_not_found'); end if;
 select * into existing from public.orders where id=p_request_id;
 if found then
   if existing.resend_of_order_id=root_id then return jsonb_build_object('state','already_reserved','order_id',existing.id); end if;
   return jsonb_build_object('state','rejected','reason','invalid_request');
 end if;
 if coalesce(original.delivery_status,original.status::text) not in ('delivered','completed','failed','timeout','verification_required') then return jsonb_build_object('state','rejected','reason','order_not_terminal'); end if;
 if exists(select 1 from public.orders o where o.resend_of_order_id=root_id and coalesce(o.delivery_status,o.status::text) in ('pending','queued','processing','scheduled','awaiting_sms'))
 or exists(select 1 from public.delivery_queue q join public.orders o on o.id=q.order_id where (o.id=root_id or o.resend_of_order_id=root_id) and q.status in ('pending','queued','processing','scheduled','awaiting_sms')) then
   return jsonb_build_object('state','rejected','reason','delivery_in_progress');
 end if;
 receiver:=public.bank_local_phone(p_receiver);
 if receiver is null or public.is_phone_blocked(receiver) is true then return jsonb_build_object('state','rejected','reason','invalid_or_blocked_phone'); end if;
 select * into pkg from public.data_packages_config where id=original.package_id and provider_id=original.provider_id and is_active is true and not coalesce(is_discovery_root,false) and cost_price>0 for share;
 if not found then return jsonb_build_object('state','rejected','reason','package_unavailable'); end if;
 select provider_name into provider from public.providers_config where id=pkg.provider_id and is_active is true for share;
 if provider is null then return jsonb_build_object('state','rejected','reason','package_unavailable'); end if;
 if not public.bank_package_allowed(receiver,pkg.selling_price,pkg.id,pkg.provider_id) then return jsonb_build_object('state','rejected','reason','package_or_receiver_invalid'); end if;
 sender:=coalesce(nullif(original.sender_phone,''),nullif(original.customer_phone,''),receiver);
 insert into public.orders(id,resend_of_order_id,customer_phone,sender_phone,receiver_phone,package_id,provider_id,package_name,data_amount,selling_price,amount,cost_price,payment_source,status,payment_status,delivery_status,is_manual,is_offline,delivery_notes)
 values(p_request_id,root_id,coalesce(original.customer_phone,sender),sender,receiver,pkg.id,pkg.provider_id,pkg.package_name,pkg.data_amount,0,0,pkg.cost_price,'manual','processing','matched','pending',true,false,'Manual resend of '||original.id::text||' by '||p_admin::text)
 returning id into created_id;
 if created_id is null then return jsonb_build_object('state','rejected','reason','order_insert_blocked'); end if;
 return jsonb_build_object('state','reserved','order_id',created_id,'provider_name',provider,'receiver_phone',receiver);
end $$;
revoke all on function public.admin_reserve_order_resend(uuid,text,uuid,uuid) from public,anon,authenticated;
grant execute on function public.admin_reserve_order_resend(uuid,text,uuid,uuid) to service_role;