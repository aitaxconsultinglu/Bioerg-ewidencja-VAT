-- Przeliczenie odczytow licznika i stanow licznika po imporcie miesiaca z potoku GPS.
--
-- DLACZEGO. Odczyt na koniec miesiaca kierownik wpisuje ostatniego dnia miesiaca, czyli
-- ZANIM potok (1. dnia nastepnego) wgra trasy. Taki odczyt dostaje wynik "oczekuje",
-- a nalicz_odczyty_pojazdu uruchamial sie dotad tylko przy zapisie odczytu albo poprawce
-- kilometrow - po imporcie nic go nie wolalo. Skutek: roznica licznik-GPS nie rozkladala
-- sie na trasy, a stan poczatkowy nowego miesiaca zostawal taki, jak policzyl potok
-- z pliku stany_licznikow.json (bez korekt naniesionych w bazie w poprzednich miesiacach).
--
-- Potok wola te funkcje zaraz po imporcie, przed powiadomieniem kierownikow. Dziala tylko
-- dla service_role (potok); przy zaakceptowanych miesiacach nalicz_odczyty_pojazdu niczego
-- w trasach nie zmienia, wiec wolanie jest bezpieczne takze przy ponownym uruchomieniu.

create or replace function public.przelicz_po_imporcie(p_rok int, p_miesiac int)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_pojazd uuid;
  v_ile    int := 0;
  v_bledy  jsonb := '[]'::jsonb;
begin
  for v_pojazd in
    select distinct ml.vehicle_id from monthly_logs ml
    where ml.rok = p_rok and ml.miesiac = p_miesiac
  loop
    begin
      perform nalicz_odczyty_pojazdu(v_pojazd);
      v_ile := v_ile + 1;
    exception when others then
      -- Jeden pojazd nie moze zatrzymac przeliczenia pozostalych.
      v_bledy := v_bledy || jsonb_build_object('vehicle_id', v_pojazd, 'blad', sqlerrm);
    end;
  end loop;

  return jsonb_build_object(
    'pojazdy', v_ile,
    'bledy', v_bledy,
    'odczyty', (select jsonb_object_agg(wynik, n) from (
                  select o.wynik::text wynik, count(*) n from odczyty_licznika o
                  where extract(year from o.data_odczytu) = p_rok
                    and extract(month from o.data_odczytu) = p_miesiac
                  group by o.wynik) x));
end $function$;

revoke all on function public.przelicz_po_imporcie(int, int) from public, anon, authenticated;
grant execute on function public.przelicz_po_imporcie(int, int) to service_role;
