-- Ile kilometrow filtr postoju zdjal z raportu Teltronic - per ewidencja (29.11.2026).
--
-- Filtr postoju dziala w potoku GPS, PRZED importem: zdejmuje kilometry naliczone przy
-- zerowej predkosci (dryf pozycji stojacego auta). Do aplikacji trafialy juz tylko
-- kilometry po filtrze, wiec administrator widzial wylacznie roznice, ktora zostala do
-- wyrownania licznikiem - a nie cala skale, w jakiej urzadzenie przeklamuje przebieg.
-- Potok zapisuje tu wynik filtra; widzi go WYLACZNIE administrator (ksiegowosc i kierownik
-- dostaja gotowy dokument).

create table if not exists public.filtr_gps (
  log_id      uuid primary key references public.monthly_logs(id) on delete cascade,
  km_raport   numeric not null,
  km_zdjete   numeric not null default 0,
  -- true: slad GPS nie pokryl raportu, filtr nic nie zdjal i zostaly km z raportu
  pominiety   boolean not null default false,
  zapisano    timestamptz not null default now()
);

alter table public.filtr_gps enable row level security;

drop policy if exists filtr_gps_administrator on public.filtr_gps;
create policy filtr_gps_administrator on public.filtr_gps
  for select to authenticated using (public.jest_administratorem());

revoke all on public.filtr_gps from anon, authenticated;
grant select on public.filtr_gps to authenticated;
grant all on public.filtr_gps to service_role;

-- Przy okazji (alarm doradcy bezpieczenstwa 29.11): kopia tras z 24.11 byla bez RLS,
-- czyli publiczna przez API; odczyt_zamykajacy byl wykonywalny bez logowania.
alter table public.kopia_trips_2026_10_przed_rozlozeniem_korekt enable row level security;
revoke all on public.kopia_trips_2026_10_przed_rozlozeniem_korekt from anon, authenticated;
revoke all on function public.odczyt_zamykajacy(uuid) from public, anon;
grant execute on function public.odczyt_zamykajacy(uuid) to authenticated;
