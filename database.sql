
-- ==========================================
-- SAI GON PHO FLORAL DATABASE
-- ==========================================

create extension if not exists pgcrypto;

-- PRODUCTS TABLE
create table if not exists public.products (
    id uuid primary key default gen_random_uuid(),
    name text not null,
    category text,
    description text,
    price numeric(10,2) not null check (price >= 0),
    stock integer not null default 0 check (stock >= 0),
    image_url text,
    is_active boolean not null default true,
    created_at timestamptz not null default now()
);

-- ORDERS TABLE
create table if not exists public.orders (
    id uuid primary key default gen_random_uuid(),
    order_number text unique not null,
    customer_name text not null,
    phone text not null,
    items jsonb not null default '[]'::jsonb,
    total numeric(10,2) not null default 0,
    payment_method text not null,
    payment_status text not null default 'Unpaid',
    status text not null default 'Pending',
    created_at timestamptz not null default now()
);

-- ENABLE ROW LEVEL SECURITY
alter table public.products enable row level security;
alter table public.orders enable row level security;

-- REMOVE OLD POLICIES IF THEY EXIST
drop policy if exists "Public can view active products"
on public.products;

drop policy if exists "Admins can manage products"
on public.products;

drop policy if exists "Admins can view orders"
on public.orders;

-- CUSTOMERS CAN VIEW ACTIVE PRODUCTS
create policy "Public can view active products"
on public.products
for select
to anon, authenticated
using (is_active = true);

-- ADMINS CAN VIEW AND MANAGE ALL PRODUCTS
create policy "Admins can manage products"
on public.products
for all
to authenticated
using (
    (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
)
with check (
    (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
);

-- ONLY ADMINS CAN VIEW ORDERS DIRECTLY
create policy "Admins can view orders"
on public.orders
for select
to authenticated
using (
    (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
);

-- DO NOT ALLOW PUBLIC DIRECT ORDER INSERTS OR UPDATES
revoke insert, update, delete
on public.orders
from anon, authenticated;

-- ==========================================
-- PLACE CUSTOMER ORDER
-- ==========================================

create or replace function public.place_customer_order(
    p_customer_name text,
    p_phone text,
    p_payment_method text,
    p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_order_id uuid;
    v_order_number text;
    v_total numeric(10,2) := 0;
    v_items jsonb := '[]'::jsonb;
    v_product record;
    v_product_data record;
begin
    if trim(coalesce(p_customer_name, '')) = '' then
        raise exception 'Please enter your name.';
    end if;

    if p_phone !~ '^[0-9]{11}$' then
        raise exception 'Please enter a valid 11-digit phone number.';
    end if;

    if p_payment_method not in (
        'GCash', 'BDO', 'Cash', 'MoMo', 'ZaloPay'
    ) then
        raise exception 'Invalid payment method.';
    end if;

    if jsonb_typeof(p_items) <> 'array'
       or jsonb_array_length(p_items) = 0 then
        raise exception 'Your cart is empty.';
    end if;

    -- Combine duplicate product IDs and lock products.
    for v_product in
        select
            (item->>'product_id')::uuid as product_id,
            sum((item->>'quantity')::integer)::integer as quantity
        from jsonb_array_elements(p_items) as item
        group by (item->>'product_id')::uuid
        order by (item->>'product_id')::uuid
    loop
        if v_product.quantity <= 0 then
            raise exception 'Invalid product quantity.';
        end if;

        select id, name, price, stock, is_active
        into v_product_data
        from public.products
        where id = v_product.product_id
        for update;

        if not found or v_product_data.is_active = false then
            raise exception 'A selected product is unavailable.';
        end if;

        if v_product_data.stock < v_product.quantity then
            raise exception 'Not enough stock for %.',
                v_product_data.name;
        end if;

        update public.products
        set stock = stock - v_product.quantity
        where id = v_product.product_id;

        v_total := v_total +
            (v_product_data.price * v_product.quantity);

        v_items := v_items || jsonb_build_array(
            jsonb_build_object(
                'product_id', v_product_data.id,
                'name', v_product_data.name,
                'price', v_product_data.price,
                'quantity', v_product.quantity
            )
        );
    end loop;

    v_order_number :=
        'SPF-' ||
        upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));

    insert into public.orders (
        order_number,
        customer_name,
        phone,
        items,
        total,
        payment_method,
        payment_status,
        status
    )
    values (
        v_order_number,
        trim(p_customer_name),
        p_phone,
        v_items,
        v_total,
        p_payment_method,
        'Unpaid',
        'Pending'
    )
    returning id into v_order_id;

    return jsonb_build_object(
        'id', v_order_id,
        'order_number', v_order_number,
        'total', v_total,
        'created_at', (
            select created_at
            from public.orders
            where id = v_order_id
        ),
        'items', v_items,
        'status', 'Pending',
        'payment_status', 'Unpaid'
    );
end;
$$;

-- ==========================================
-- CANCEL ORDER WITHIN FIVE MINUTES
-- ==========================================

create or replace function public.cancel_customer_order(
    p_order_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_order public.orders%rowtype;
    v_item jsonb;
begin
    -- Lock the order to prevent two cancellation attempts.
    select *
    into v_order
    from public.orders
    where id = p_order_id
    for update;

    if not found then
        raise exception 'Order not found.';
    end if;

    if v_order.status <> 'Pending' then
        raise exception 'This order can no longer be cancelled.';
    end if;

    if clock_timestamp() >
       v_order.created_at + interval '5 minutes' then
        raise exception 'The five-minute cancellation period has expired.';
    end if;

    -- Restore the stock for each ordered product.
    for v_item in
        select value
        from jsonb_array_elements(v_order.items)
    loop
        update public.products
        set stock = stock + (v_item->>'quantity')::integer
        where id = (v_item->>'product_id')::uuid;
    end loop;

    update public.orders
    set status = 'Cancelled'
    where id = p_order_id;

    return jsonb_build_object(
        'success', true,
        'status', 'Cancelled',
        'message', 'Your order has been cancelled.'
    );
end;
$$;

-- ALLOW CUSTOMERS TO USE THE TWO SECURE FUNCTIONS
revoke all on function public.place_customer_order(
    text, text, text, jsonb
) from public;

revoke all on function public.cancel_customer_order(
    uuid
) from public;

grant execute on function public.place_customer_order(
    text, text, text, jsonb
) to anon, authenticated;

grant execute on function public.cancel_customer_order(
    uuid
) to anon, authenticated;

-- ==========================================
-- SAMPLE FLOWER PRODUCTS
-- RUN THIS INSERT ONLY ONCE
-- ==========================================

insert into public.products
(name, category, description, price, stock, image_url)
select *
from (values
    (
        'Red Roses',
        'Bestsellers',
        'A beautiful arrangement of red roses.',
        350::numeric,
        20,
        'rose.png'
    ),
    (
        'Pink Roses',
        'New Arrivals',
        'Lovely pink roses for special occasions.',
        350::numeric,
        20,
        'flower1.png'
    ),
    (
        'Sunflowers',
        'Bestsellers',
        'Bright sunflowers to make someone smile.',
        300::numeric,
        20,
        'flower2.png'
    ),
    (
        'White Lilies',
        'New Arrivals',
        'Elegant white lilies for every occasion.',
        400::numeric,
        20,
        'flower3.png'
    ),
    (
        'Tulips',
        'Bestsellers',
        'Fresh and colorful tulips.',
        350::numeric,
        20,
        'flower4.png'
    )
) as sample(name, category, description, price, stock, image_url)
where not exists (
    select 1
    from public.products p
    where p.name = sample.name
);
