-- Roznica licznik-GPS tylko tam, gdzie sa wiarygodne odczyty (decyzja klienta 2.12.2026).
--
-- Dotad punktem odniesienia byl stan poczatkowy ewidencji (stan_licznika_poczatek), ktory
-- przy autach bez odczytu z konca poprzedniego miesiaca pochodzi z sumowania GPS od lipca.
-- Taki "poczatek" potrafi rozjechac sie z licznikiem o setki km, a cala ta roznica szla do
-- rozlozenia na trasy biezacego miesiaca - czyli przeklamywala ewidencje.
--
-- Teraz porownujemy ODCZYT z ODCZYTEM:
--   roznica = stan_teraz - (stan z odczytu na ostatni dzien poprzedniego miesiaca
--                           + km z GPS miedzy tymi dwoma odczytami)
-- Bez odczytu bazowego nie ma porownania: wynik 'brak_bazy', nic sie nie rozklada,
-- dokument zostaje z kilometrami z GPS. Od kolejnego miesiaca baza juz bedzie.
-- Roznica wieksza niz max(50 km, 30% przebiegu z GPS) albo niemozliwa do rozlozenia na
-- przejazdy po terenie zakladu: wynik 'do_wyjasnienia', dokument bez zmian (bez wiersza
-- korekty), roznice widzi administrator.

create or replace function public.odczyt_bazowy(p_odczyt_id uuid)
returns odczyty_licznika
language sql stable security definer
set search_path to 'public'
as $function$
  select b.* from odczyty_licznika o
  join odczyty_licznika b
    on b.vehicle_id = o.vehicle_id
   and b.rodzaj = 'koniec_miesiaca'
   and b.data_odczytu = (date_trunc('month', o.data_odczytu) - interval '1 day')::date
  where o.id = p_odczyt_id
  limit 1;
$function$;

-- Km z GPS pojazdu miedzy dwoma odczytami (wszystkie ewidencje, bez wierszy korekty).
-- Odczyt bez godziny obejmuje caly dzien; trasy bez godzin licza sie calym dniem.
create or replace function public.km_gps_miedzy(
  p_vehicle_id uuid, p_od_data date, p_od_godz time, p_do_data date, p_do_godz time)
returns numeric
language sql stable security definer
set search_path to 'public'
as $function$
  select coalesce(sum(t.km), 0)
  from trips t join monthly_logs ml on ml.id = t.log_id
  where ml.vehicle_id = p_vehicle_id and not coalesce(t.korekta, false)
    and (t.data_wyjazdu > p_od_data
         or (t.data_wyjazdu = p_od_data and p_od_godz is not null
             and t.godzina_od is not null and t.godzina_od >= p_od_godz))
    and (t.data_wyjazdu < p_do_data
         or (t.data_wyjazdu = p_do_data
             and (p_do_godz is null or t.godzina_do is null or t.godzina_do <= p_do_godz)));
$function$;

revoke all on function public.odczyt_bazowy(uuid) from public, anon, authenticated;
revoke all on function public.km_gps_miedzy(uuid, date, time, date, time) from public, anon, authenticated;

create or replace function public.nalicz_odczyty_pojazdu(p_vehicle_id uuid)
returns void
language plpgsql security definer
set search_path to 'public'
as $function$
declare
  o           record;
  b           odczyty_licznika;
  v_log_id    uuid;
  v_status    status_ewidencji;
  v_wyliczony numeric;
  v_roznica   numeric;
  c_prog      constant numeric := 1.0;
begin
  perform przelicz_licznik_pojazdu(p_vehicle_id);

  for o in
    select * from odczyty_licznika where vehicle_id = p_vehicle_id order by data_odczytu
  loop
    select ml.id, ml.status into v_log_id, v_status
    from monthly_logs ml
    where ml.vehicle_id = p_vehicle_id
      and ml.rok = extract(year from o.data_odczytu)::smallint
      and ml.miesiac = extract(month from o.data_odczytu)::smallint;

    if v_log_id is null then
      update odczyty_licznika
         set wynik = 'oczekuje', stan_wyliczony = null, korekta_km = null,
             korekta_trip_id = null, log_id = null, naliczono_at = now()
       where id = o.id;
      continue;
    end if;

    if v_status = 'zaakceptowana' and o.rodzaj = 'koniec_miesiaca'
       and not jest_administratorem() then
      update odczyty_licznika
         set wynik = 'zablokowany', log_id = v_log_id, naliczono_at = now()
       where id = o.id;
      continue;
    end if;

    if o.korekta_trip_id is not null then
      delete from trips where id = o.korekta_trip_id;
      perform przelicz_licznik_pojazdu(p_vehicle_id);
    end if;

    if o.rodzaj = 'koniec_miesiaca'
       and o.data_odczytu = (date_trunc('month', o.data_odczytu) + interval '1 month - 1 day')::date then
      update monthly_logs set stan_licznika_koniec_rzeczywisty = o.stan where id = v_log_id;
    end if;

    b := odczyt_bazowy(o.id);
    if b.id is null then
      -- Brak wiarygodnego punktu odniesienia - nie porownujemy i nic nie rozkladamy.
      update odczyty_licznika
         set wynik = case when o.rodzaj = 'kontrolny' then 'kontrolny' else 'brak_bazy' end,
             stan_wyliczony = null, korekta_km = null,
             korekta_trip_id = null, log_id = v_log_id, naliczono_at = now()
       where id = o.id;
      continue;
    end if;

    v_wyliczony := round(b.stan + km_gps_miedzy(p_vehicle_id, b.data_odczytu, b.godzina_odczytu,
                                                o.data_odczytu, o.godzina_odczytu), 2);
    v_roznica := round(o.stan - v_wyliczony, 2);

    if o.rodzaj = 'kontrolny' then
      update odczyty_licznika
         set wynik = 'kontrolny', stan_wyliczony = v_wyliczony, korekta_km = v_roznica,
             korekta_trip_id = null, log_id = v_log_id, naliczono_at = now()
       where id = o.id;
      continue;
    end if;

    -- Roznica niewiarygodna (np. odczyt przepisany z poprzedniego miesiaca, auto bez
    -- czesci przejazdow w GPS): nie zmieniamy dokumentu, sprawa dla administratora.
    if abs(v_roznica) > greatest(50, 0.30 * (v_wyliczony - b.stan)) then
      update odczyty_licznika
         set wynik = 'do_wyjasnienia', stan_wyliczony = v_wyliczony, korekta_km = v_roznica,
             korekta_trip_id = null, log_id = v_log_id, naliczono_at = now()
       where id = o.id;
      continue;
    end if;

    if abs(v_roznica) < c_prog then
      update odczyty_licznika
         set wynik = 'zgodny', stan_wyliczony = v_wyliczony, korekta_km = v_roznica,
             korekta_trip_id = null, log_id = v_log_id, naliczono_at = now()
       where id = o.id;
      continue;
    end if;

    update odczyty_licznika
       set wynik = 'rozlozony', stan_wyliczony = v_wyliczony, korekta_km = v_roznica,
           korekta_trip_id = null, log_id = v_log_id, naliczono_at = now()
     where id = o.id;

    begin
      perform rozloz_korekte_wewnetrznie(o.id);
    exception when others then
      -- Nie da sie rozlozyc na przejazdy po terenie zakladu: NIE dopisujemy wiersza korekty
      -- (zmienialby stan koncowy dokumentu) - roznica czeka na decyzje administratora.
      update odczyty_licznika
         set wynik = 'do_wyjasnienia', korekta_trip_id = null, naliczono_at = now()
       where id = o.id;
    end;
  end loop;
end $function$;

create or replace function public.rozloz_korekte_wewnetrznie(p_odczyt_id uuid)
returns jsonb
language plpgsql security definer
set search_path to 'public'
as $function$
declare
  o            odczyty_licznika;
  b            odczyty_licznika;
  v_do_rozl    numeric;
  v_pula       numeric;
  v_pojemnosc  numeric;
  v_reszta     numeric;
  v_najwieksza uuid;
  c_max_ujemna   constant numeric := 0.90;
  c_max_dodatnia constant numeric := 0.25;
begin
  select * into o from odczyty_licznika where id = p_odczyt_id;
  if o.id is null then
    raise exception 'Nie ma takiego odczytu licznika.' using errcode = 'check_violation';
  end if;
  if o.log_id is null then
    raise exception 'Odczyt nie jest przypisany do zadnej ewidencji.' using errcode = 'check_violation';
  end if;
  b := odczyt_bazowy(o.id);
  if b.id is null then
    raise exception 'Brak odczytu licznika z konca poprzedniego miesiaca - nie ma wiarygodnej '
                    'bazy do porownania, roznicy nie rozkladamy.' using errcode = 'check_violation';
  end if;

  v_do_rozl := round(o.stan - (b.stan + km_gps_miedzy(o.vehicle_id, b.data_odczytu,
                     b.godzina_odczytu, o.data_odczytu, o.godzina_odczytu)), 2);

  if abs(v_do_rozl) < 0.01 then
    delete from trips where odczyt_id = o.id and korekta;
    perform przelicz_licznik_pojazdu(o.vehicle_id);
    return jsonb_build_object('rozlozono', 0, 'tras', 0, 'powod', 'roznica ponizej 0,01 km');
  end if;

  -- Pula: przejazdy po terenie zakladu z tej ewidencji, zakonczone do godziny odczytu.
  create temp table if not exists _pula (id uuid, km numeric, waga numeric) on commit drop;
  delete from _pula;
  insert into _pula (id, km)
  select t.id, t.km from trips t
  where t.log_id = o.log_id and not coalesce(t.korekta, false) and t.km > 0
    and coalesce(t.dokad_zrodlowy, '') ilike '%Jazda po terenie%'
    and (t.data_wyjazdu > b.data_odczytu)
    and (t.data_wyjazdu < o.data_odczytu
         or (t.data_wyjazdu = o.data_odczytu
             and (o.godzina_odczytu is null or t.godzina_do is null
                  or t.godzina_do <= o.godzina_odczytu)));

  select coalesce(sum(km), 0) into v_pula from _pula;
  v_pojemnosc := v_pula * case when v_do_rozl < 0 then c_max_ujemna else c_max_dodatnia end;

  if v_pula <= 0 then
    raise exception 'Brak przejazdow po terenie zakladu przed odczytem - roznicy % km nie ma '
                    'na czym rozlozyc.', v_do_rozl using errcode = 'check_violation';
  end if;
  if abs(v_do_rozl) > v_pojemnosc then
    raise exception 'Roznica % km jest za duza wzgledem przejazdow po terenie zakladu (% km), '
                    'zeby rozlozyc ja tylko na nie.', v_do_rozl, round(v_pula, 2)
      using errcode = 'check_violation';
  end if;

  update _pula set waga = km / v_pula;
  update trips t set km_gps = t.km from _pula p where p.id = t.id and t.km_gps is null;
  update trips t set km = round(t.km + v_do_rozl * p.waga, 2), korekta_z_odczytu = o.id
  from _pula p where p.id = t.id;

  v_reszta := round(o.stan - (b.stan + km_gps_miedzy(o.vehicle_id, b.data_odczytu,
                    b.godzina_odczytu, o.data_odczytu, o.godzina_odczytu)), 2);
  if abs(v_reszta) >= 0.01 then
    select id into v_najwieksza from _pula order by km desc limit 1;
    update trips set km = round(km + v_reszta, 2) where id = v_najwieksza;
  end if;

  delete from trips where odczyt_id = o.id and korekta;
  update odczyty_licznika set korekta_trip_id = null, naliczono_at = now() where id = o.id;
  perform przelicz_licznik_pojazdu(o.vehicle_id);

  return jsonb_build_object(
    'rozlozono', v_do_rozl,
    'tras', (select count(*) from _pula),
    'pula', 'jazda po terenie zakladu');
end $function$;
