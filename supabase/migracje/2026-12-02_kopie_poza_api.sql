-- Stare kopie zapasowe (kopia_*) z public do schematu kopie, niedostepnego przez API.
-- Alarm Supabase z 28.11.2026 dotyczyl wlasnie takiej kopii z wylaczonym RLS.
do $$ declare t text;
begin
  for t in select tablename from pg_tables where schemaname = 'public' and tablename like 'kopia\_%' loop
    execute format('alter table public.%I set schema kopie', t);
  end loop;
end $$;
revoke all on all tables in schema kopie from public, anon, authenticated;
