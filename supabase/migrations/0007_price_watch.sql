-- Prisbevakning: listor med utvalda varor (först kaffe) och deras prishistorik.

-- 1. Historiken får en koppling till produkten, så att den finns kvar även när
--    ett erbjudande tas bort.
alter table public.price_history add column product_id bigint references public.products(id) on delete set null;
update public.price_history h set product_id = o.product_id
  from public.offers o where o.store_id = h.store_id and o.store_sku = h.store_sku and h.product_id is null;
create index price_history_product_idx on public.price_history (product_id, observed_at);

create or replace function private.fill_history_product() returns trigger
language plpgsql as $$
begin
  if new.product_id is null then
    select product_id into new.product_id from public.offers
     where store_id = new.store_id and store_sku = new.store_sku;
  end if;
  return new;
end $$;
create trigger price_history_fill_product before insert on public.price_history
  for each row execute function private.fill_history_product();

-- 2. När en vara försvinner från en butik (t.ex. ett ICA-erbjudande som gått ut)
--    sparas en rad utan pris, så att historiken visar att priset upphörde.
create or replace function public.prune_store_offers(p_token text, p_store text, p_before timestamptz)
returns integer
language plpgsql security definer
set search_path to 'public', 'private'
as $$
declare n int;
begin
  perform private.check_token(p_token);
  insert into public.price_history (store_id, store_sku, product_id, price, promo_price)
    select store_id, store_sku, product_id, null, null
    from public.offers where store_id = p_store and last_seen < p_before;
  delete from public.offers where store_id = p_store and last_seen < p_before;
  get diagnostics n = row_count;
  return n;
end $$;

-- 3. Bevakningslistor
create table public.watch_items (
  list        text not null,          -- t.ex. 'kaffe'
  product_id  bigint not null references public.products(id) on delete cascade,
  label       text not null,
  sort        int not null default 0,
  primary key (list, product_id)
);
alter table public.watch_items enable row level security;
create policy "read watch items" on public.watch_items for select to anon, authenticated using (true);

insert into public.watch_items (list, product_id, label, sort) values
  ('kaffe', 4354, 'Gevalia Mellanrost', 1),
  ('kaffe', 4555, 'Löfbergs Mellanrost', 2),
  ('kaffe', 4683, 'Arvid Nordquist Gran Dia', 3),
  ('kaffe', 3200, 'Zoégas Skånerost', 4);

-- 4. All data för en bevakningslista i ett anrop
create or replace function public.price_watch(p_list text)
returns jsonb
language sql stable
set search_path = public
as $$
  select jsonb_build_object(
    'products', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', p.id, 'label', w.label, 'name', p.name, 'brand', p.brand, 'ean', p.ean,
        'size', p.size, 'grams', nullif(substring(p.size_norm from '^(\d+)g$'), '')::int,
        'image_url', p.image_url,
        'offers', coalesce((
          select jsonb_agg(jsonb_build_object(
            'store_id', o.store_id, 'price', o.price, 'promo_price', o.promo_price,
            'promo_text', o.promo_text, 'url', o.url, 'last_seen', o.last_seen))
          from offers o where o.product_id = p.id), '[]'::jsonb)
      ) order by w.sort)
      from watch_items w join products p on p.id = w.product_id
      where w.list = p_list), '[]'::jsonb),
    'history', coalesce((
      select jsonb_agg(jsonb_build_array(h.product_id, h.store_id, h.observed_at, h.price, h.promo_price)
                       order by h.observed_at)
      from price_history h
      where h.product_id in (select product_id from watch_items where list = p_list)), '[]'::jsonb),
    'stores', coalesce((
      select jsonb_agg(jsonb_build_object('id', s.id, 'chain', s.chain, 'name', s.name, 'coverage', s.coverage))
      from stores s
      where s.id in (select h.store_id from price_history h
                     where h.product_id in (select product_id from watch_items where list = p_list))), '[]'::jsonb)
  )
$$;
grant execute on function public.price_watch(text) to anon, authenticated;
