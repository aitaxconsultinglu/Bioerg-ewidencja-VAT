-- Od ewidencji za grudzien 2026 stan licznika na poczatek miesiaca bierze sie z ODCZYTU
-- (decyzja klienta 2.12.2026), a nie z sumowania GPS od lipca.
--
-- Poczatek miesiaca = odczyt "koniec_miesiaca" z ostatniego dnia poprzedniego miesiaca
--                     + km z GPS z tras tego dnia rozpoczetych po godzinie odczytu
--                       (te trasy sa jeszcze w poprzedniej ewidencji, a licznik ich nie zawiera).
-- Bez takiego odczytu zostaje dotychczasowy lancuch (koniec poprzedniej ewidencji).
-- Miesiace do listopada 2026 wlacznie licza sie jak dotad - zaakceptowane dokumenty nie
-- zmieniaja stanow. Miedzy listopadem a grudniem moze wiec byc jednorazowy, jawny przeskok
-- rowny bledowi GPS z poprzednich miesiecy (w jednym z aut ok. -416 km za IX-XI).

create or replace function public.przelicz_licznik_pojazdu(p_vehicle_id uuid)
returns void
language plpgsql security definer
set search_path to 'public'
as $function$
declare
  r      record;
  b      odczyty_licznika;
  v_stan numeric := null;
begin
  for r in
    select ml.id, ml.rok, ml.miesiac, ml.stan_licznika_poczatek,
           coalesce((select sum(t.km) from trips t where t.log_id = ml.id), 0) as suma
    from monthly_logs ml
    where ml.vehicle_id = p_vehicle_id
    order by ml.rok, ml.miesiac
  loop
    -- Pierwszy miesiac w bazie wyznacza punkt startowy - jego stan poczatkowy pochodzi
    -- z potoku GPS (rejestr floty z 31.08.2026).
    if v_stan is null then
      v_stan := coalesce(r.stan_licznika_poczatek, 0);
    end if;

    if (r.rok, r.miesiac) >= (2026, 12) then
      select o.* into b from odczyty_licznika o
      where o.vehicle_id = p_vehicle_id and o.rodzaj = 'koniec_miesiaca'
        and o.data_odczytu = (make_date(r.rok, r.miesiac, 1) - interval '1 day')::date
      limit 1;
      if b.id is not null then
        v_stan := round(b.stan + km_gps_miedzy(p_vehicle_id, b.data_odczytu, b.godzina_odczytu,
                                               b.data_odczytu, null), 2);
      end if;
      b := null;
    end if;

    update monthly_logs
       set stan_licznika_poczatek = v_stan,
           stan_licznika_koniec   = round(v_stan + r.suma, 2)
     where id = r.id;
    v_stan := round(v_stan + r.suma, 2);
  end loop;
end $function$;
