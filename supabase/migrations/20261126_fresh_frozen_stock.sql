-- PDV Açaí: estoque separado fresco/congelado
-- Execute uma única vez no Supabase > SQL Editor.
alter table public.sale_items
  add column if not exists stock_type text not null default 'fresh';

create table if not exists public.frozen_stock_movements (
  id uuid primary key default gen_random_uuid(),
  liters_delta numeric(12,3) not null,
  reason text not null,
  sale_id uuid null references public.sales(id),
  created_by uuid null references auth.users(id),
  created_at timestamptz not null default now()
);

create table if not exists public.freezing_entries (
  id uuid primary key default gen_random_uuid(),
  liters numeric(12,3) not null check (liters > 0),
  entry_date date not null default (now() at time zone 'America/Sao_Paulo')::date,
  created_by uuid null references auth.users(id),
  created_at timestamptz not null default now()
);

create or replace view public.acai_stock_balances as
select 'fresh'::text as stock_type, greatest(coalesce(public.get_acai_stock(),0),0)::numeric as liters
union all
select 'frozen'::text, greatest(coalesce(sum(liters_delta),0),0)::numeric
from public.frozen_stock_movements;

create or replace function public.pdv_require_admin()
returns void language plpgsql security definer set search_path=public as $$
begin
  if not exists(select 1 from public.profiles where id=auth.uid() and role='admin' and active=true) then
    raise exception 'Apenas o administrador pode realizar esta operação.';
  end if;
end; $$;

create or replace function public.transfer_acai_to_frozen(p_liters numeric)
returns void language plpgsql security definer set search_path=public as $$
declare v_available numeric;
begin
  perform public.pdv_require_admin();
  if p_liters is null or p_liters <= 0 then raise exception 'Informe uma quantidade válida.'; end if;
  select coalesce(public.get_acai_stock(),0) into v_available;
  if p_liters > v_available then raise exception 'Estoque fresco insuficiente. Disponível: % L',v_available; end if;
  insert into public.stock_adjustments(liters_delta,reason,created_by)
  values(-p_liters,'Transferência para congelamento',auth.uid());
  insert into public.frozen_stock_movements(liters_delta,reason,created_by)
  values(p_liters,'Entrada por congelamento',auth.uid());
  insert into public.freezing_entries(liters,created_by)
  values(p_liters,auth.uid());
end; $$;

create or replace function public.adjust_acai_stock(p_stock_type text,p_target_liters numeric,p_reason text default 'Ajuste manual')
returns void language plpgsql security definer set search_path=public as $$
declare v_current numeric; v_delta numeric;
begin
  perform public.pdv_require_admin();
  if p_target_liters is null or p_target_liters < 0 then raise exception 'Quantidade inválida.'; end if;
  if p_stock_type='fresh' then
    select coalesce(public.get_acai_stock(),0) into v_current;
    v_delta=p_target_liters-v_current;
    if v_delta<>0 then
      insert into public.stock_adjustments(liters_delta,reason,created_by)
      values(v_delta,coalesce(p_reason,'Ajuste manual'),auth.uid());
    end if;
  elsif p_stock_type='frozen' then
    select coalesce(sum(liters_delta),0) into v_current from public.frozen_stock_movements;
    v_delta=p_target_liters-v_current;
    if v_delta<>0 then
      insert into public.frozen_stock_movements(liters_delta,reason,created_by)
      values(v_delta,coalesce(p_reason,'Ajuste manual'),auth.uid());
    end if;
  else raise exception 'Tipo de estoque inválido.';
  end if;
end; $$;

-- Mantém o mecanismo atual de baixa do estoque fresco nas vendas existentes.
-- Itens congelados entram temporariamente com unit_liters=0 para não acionarem
-- a baixa antiga do fresco; em seguida recebem os litros reais no histórico.
create or replace function public.register_acai_sale(p_sale jsonb,p_items jsonb)
returns void language plpgsql security definer set search_path=public as $$
declare v_sale_id uuid; v_item jsonb; v_liters numeric; v_available numeric;
begin
  if auth.uid() is null then raise exception 'Faça login novamente.'; end if;
  v_sale_id=(p_sale->>'id')::uuid;
  insert into public.sales(id,sold_at,payment_method,subtotal,discount,total,received,change_amount,created_by)
  values(v_sale_id,(p_sale->>'sold_at')::timestamptz,p_sale->>'payment_method',
    (p_sale->>'subtotal')::numeric,(p_sale->>'discount')::numeric,(p_sale->>'total')::numeric,
    nullif(p_sale->>'received','')::numeric,coalesce(nullif(p_sale->>'change_amount','')::numeric,0),auth.uid());

  for v_item in select value from jsonb_array_elements(p_items) loop
    if coalesce(v_item->>'stock_type','fresh')='frozen' then
      v_liters=coalesce((v_item->>'unit_liters')::numeric,0)*coalesce((v_item->>'quantity')::numeric,0);
      select coalesce(sum(liters_delta),0) into v_available from public.frozen_stock_movements;
      if v_liters>v_available then raise exception 'Estoque congelado insuficiente.'; end if;
      insert into public.sale_items(sale_id,product_id,product_name,quantity,unit_price,total,unit_liters,stock_type)
      values(v_sale_id,nullif(v_item->>'product_id','')::uuid,v_item->>'product_name',
        (v_item->>'quantity')::numeric,(v_item->>'unit_price')::numeric,(v_item->>'total')::numeric,0,'frozen');
      update public.sale_items set unit_liters=coalesce((v_item->>'unit_liters')::numeric,0)
        where sale_id=v_sale_id and product_name=v_item->>'product_name' and stock_type='frozen';
      insert into public.frozen_stock_movements(liters_delta,reason,sale_id,created_by)
      values(-v_liters,'Venda de açaí congelado',v_sale_id,auth.uid());
    else
      insert into public.sale_items(sale_id,product_id,product_name,quantity,unit_price,total,unit_liters,stock_type)
      values(v_sale_id,nullif(v_item->>'product_id','')::uuid,v_item->>'product_name',
        (v_item->>'quantity')::numeric,(v_item->>'unit_price')::numeric,(v_item->>'total')::numeric,
        coalesce((v_item->>'unit_liters')::numeric,0),'fresh');
    end if;
  end loop;
end; $$;

create or replace function public.delete_acai_sale(p_sale_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare v_sale public.sales%rowtype; v_liters numeric;
begin
  perform public.pdv_require_admin();
  select * into v_sale from public.sales where id=p_sale_id and deleted_at is null for update;
  if not found then raise exception 'Venda não encontrada ou já removida.'; end if;
  select coalesce(sum(quantity*unit_liters),0) into v_liters
    from public.sale_items where sale_id=p_sale_id and stock_type='frozen';
  if v_liters>0 then
    insert into public.frozen_stock_movements(liters_delta,reason,sale_id,created_by)
    values(v_liters,'Estorno de venda removida',p_sale_id,auth.uid());
  end if;
  update public.sales set deleted_at=now() where id=p_sale_id;
end; $$;

grant select on public.acai_stock_balances, public.freezing_entries to authenticated;
grant execute on function public.transfer_acai_to_frozen(numeric) to authenticated;
grant execute on function public.adjust_acai_stock(text,numeric,text) to authenticated;
grant execute on function public.register_acai_sale(jsonb,jsonb) to authenticated;
grant execute on function public.delete_acai_sale(uuid) to authenticated;


-- Estoque fresco: ignora itens vendidos do estoque congelado.
-- Registros antigos recebem stock_type='fresh' pelo DEFAULT acima.
create or replace function public.get_acai_stock()
returns numeric
language sql
stable
security definer
set search_path to 'public'
as $function$
  select greatest(
    0,
    coalesce((select sum(p.total_liters) from public.purchases p),0)
    + coalesce((select sum(a.liters_delta) from public.stock_adjustments a),0)
    - coalesce((
      select sum(si.quantity * si.unit_liters)
      from public.sale_items si
      join public.sales s on s.id=si.sale_id
      where s.deleted_at is null
        and si.unit_liters > 0
        and coalesce(si.stock_type,'fresh')='fresh'
    ),0)
  );
$function$;
