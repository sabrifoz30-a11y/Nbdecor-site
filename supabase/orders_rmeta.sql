-- Retail panel markers (callback/postponed, agent, spam review) live in their own column,
-- so the fraud "flags" array written by place_order keeps its format.
alter table public.orders add column if not exists rmeta jsonb;
update public.orders set rmeta = coalesce(rmeta,'{}'::jsonb) || flags, flags = null where jsonb_typeof(flags) = 'object';
