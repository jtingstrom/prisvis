-- Sökningen ska inte bry sig om accenter: "greve" hittar "Grevé", "creme" hittar "Crème".
-- Å, ä och ö är egna bokstäver i svenskan och behålls.

create or replace function public.fold(t text) returns text
language sql immutable parallel safe as $$
  select translate(lower(t), 'éèêëáàâãíìîïóòôõúùûüçñ', 'eeeeaaaaiiiioooouuuucn')
$$;

create or replace function public.search_products(q text, max_results int default 60, p_category text default null)
returns table (
  product_id bigint, ean text, name text, brand text, size text, image_url text, category text,
  category_group text, offers jsonb, min_price numeric, rank int
)
language sql stable
set search_path = public, extensions
as $$
  with input as (
    select trim(regexp_replace(public.fold(q), '[^[:alnum:]åäö %.,-]', '', 'g')) as t
  ),
  syn as (
    select i.t, s.category,
           array(select distinct public.fold(x) from unnest(array_prepend(i.t, coalesce(s.also, '{}'))) x) as terms
    from input i left join public.search_synonyms s on public.fold(s.term) = i.t
  ),
  hits as (
    select p.*, public.fold(p.name) as fname,
      (select min(
         case
           when public.fold(p.name) ~ ('^' || x || '(\M|$)') then 0
           when public.fold(p.name) ~ ('\m' || x || '\M') then 1
           when public.fold(p.name) like '%' || x || '%' then 3
           else 9 end)
       from unnest(syn.terms) x) as name_rank,
      case
        when syn.category is not null and p.category_group = syn.category then 0
        when p.category_group = 'Djur' and coalesce(syn.category, '') <> 'Djur' then 4
        when p.category_group in ('Hälsa & skönhet', 'Hem & hushåll') then 3
        else 1 end as cat_rank
    from public.products p, syn
    where (public.fold(p.name) like any (select '%' || x || '%' from unnest(syn.terms) x)
           or public.fold(p.brand) like '%' || syn.t || '%' or p.ean = syn.t)
      and (p_category is null or p.category_group = p_category)
  ),
  ranked as (
    select h.*, (h.name_rank * 2 + h.cat_rank) as rank
    from hits h
    where h.name_rank < 9 or public.fold(h.brand) like '%' || (select t from input) || '%' or h.ean = (select t from input)
    order by rank, length(h.name), h.name
    limit greatest(1, least(max_results, 150))
  )
  select r.id, r.ean, r.name, r.brand, r.size, r.image_url, r.category, r.category_group,
    coalesce(jsonb_agg(jsonb_build_object(
        'store_id', o.store_id, 'chain', s.chain, 'store', s.name, 'price', o.price,
        'promo_price', o.promo_price, 'promo_text', o.promo_text,
        'compare_price', o.compare_price, 'compare_unit', o.compare_unit,
        'url', o.url, 'in_stock', o.in_stock, 'last_seen', o.last_seen)
      order by coalesce(o.promo_price, o.price)) filter (where o.store_id is not null), '[]'::jsonb),
    min(coalesce(o.promo_price, o.price)),
    r.rank
  from ranked r
  left join public.offers o on o.product_id = r.id
  left join public.stores s on s.id = o.store_id
  group by r.id, r.ean, r.name, r.brand, r.size, r.image_url, r.category, r.category_group, r.rank
  order by r.rank, count(o.store_id) desc, min(coalesce(o.promo_price, o.price));
$$;
grant execute on function public.search_products(text, int, text) to anon, authenticated;
