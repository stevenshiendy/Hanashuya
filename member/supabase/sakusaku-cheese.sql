-- Sakusaku Choux Cheese (Glenn, 27 Dec 2026): the cheese version of Sakusaku Choux, Rp42.000 at the booth.
-- Run in the Supabase SQL Editor after sakusaku.sql. Safe to run again: it only adds what is missing,
-- so prices, costs and recipes the owner changed later stay as they are.
--
-- It has its own pack stock, so the two kinds are counted apart. Packing: owner page > Transaksi >
-- Produksi > Sakusaku Choux Cheese, n pack. It takes the same 25 Kulit afkir Mini, 1 Standing bag
-- Sakusaku and 1 Stiker Sakusaku as the plain one.
-- The cheese itself is not in the recipe or the harga pokok yet (Rp1.876 = bag + sticker): add it in
-- Stok > Barang and Resep produksi once the amount and cost per pack are known.

insert into public.stock_items (code, name, unit, low_level, closes_at_zero, sort, unit_cost)
values ('sakusaku_cheese', 'Sakusaku Choux Cheese', 'pack', 3, false, 17, 1876)
on conflict do nothing;

-- Production recipe of 1 pack, only when it has none.
insert into public.stock_production_recipes (item_id, component_id, qty)
select p.id, c.id, x.q from (values ('kulit_afkir', 25), ('standing_bag', 1), ('stiker_sakusaku', 1)) as x(code, q)
  join public.stock_items c on c.code = x.code
  join public.stock_items p on p.code = 'sakusaku_cheese'
 where not exists (select 1 from public.stock_production_recipes r where r.item_id = p.id);

-- The till product (category Lainnya, no flavour, not a box).
insert into public.menu_items (name, price, sort, active, code, is_box, needs_flavour, pos_only, pos_name, category_id)
select 'Sakusaku Choux Cheese isi 25', 42000, 81, true, 'saku25_cheese', false, false, true, 'Sakusaku Choux Cheese isi 25',
  (select id from public.pos_categories where name = 'Lainnya')
 where not exists (select 1 from public.menu_items where code = 'saku25_cheese')
on conflict (name) do nothing;

-- Sales recipe: 1 pack per sale, only when it has none.
insert into public.stock_recipes (product_id, flavour_id, item_id, qty)
select m.id, null, i.id, 1 from public.menu_items m, public.stock_items i
 where m.code = 'saku25_cheese' and i.code = 'sakusaku_cheese'
   and not exists (select 1 from public.stock_recipes r where r.product_id = m.id);
