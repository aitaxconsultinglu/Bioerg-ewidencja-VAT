-- Rozklad roznicy licznik-GPS: tylko trasy do godziny odczytu, tylko jazdy po terenie zakladu
-- (decyzja klienta 29.11.2026).
--
-- 1. Odczyt licznika sluzy do wykrycia, o ile GPS sie myli - nie do przepisywania
--    rzeczywistosci. Trasy zakonczone PO godzinie odczytu zostaja dokladnie takie, jak
--    zapisal je GPS, i normalnie licza sie do ewidencji miesiaca. Dotad roznica liczona
--    byla wzgledem WSZYSTKICH tras miesiaca, wiec kursy z popoludnia ostatniego dnia
--    wchlanial rozklad (ewidencja konczyla sie na stanie licznika z godziny odczytu).
--    Teraz porownanie i pula sa ograniczone tak samo jak w nalicz_odczyty_pojazdu:
--    data < dzien odczytu albo ten sam dzien i godzina_do <= godzina odczytu.
-- 2. Roznica trafia WYLACZNIE na przejazdy po terenie zakladu ("Jazda po terenie"), bo tam
--    powstaje blad GPS. Usuniety zostal awaryjny rozklad na wszystkie trasy miesiaca:
--    gdy przejazdy po terenie nie pomieszcza roznicy (limity 90% / 25%), rozklad sie nie
--    odbywa i zostaje wiersz korekty widoczny tylko dla administratora.
-- 3. odczyt_zamykajacy nie zwraca porownania (stan_wyliczony, korekta_km) nikomu poza
--    administratorem - kierownik i ksiegowosc nie maja widziec roznicy, a funkcja jest
--    wolana z przegladarki.

create or replace function public.rozloz_korekte_wewnetrznie(p_odczyt_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  o            odczyty_licznika;
  v_log        monthly_logs;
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
  select * into v_log from monthly_logs where id = o.log_id;

  create temp table if not exists _do_odczytu (id uuid, km numeric, teren boolean) on commit drop;
  delete from _do_odczytu;
  insert into _do_odczytu (id, km, teren)
  select t.id, t.km, coalesce(t.dokad_zrodlowy, '') ilike '%Jazda po terenie%'
  from trips t
  where t.log_id = o.log_id and not coalesce(t.korekta, false)
    and (t.data_wyjazdu < o.data_odczytu
         or (t.data_wyjazdu = o.data_odczytu
             and (o.godzina_odczytu is null or t.godzina_do is null
                  or t.godzina_do <= o.godzina_odczytu)));

  v_do_rozl := round(o.stan - (coalesce(v_log.stan_licznika_poczatek, 0)
    + coalesce((select sum(km) from _do_odczytu), 0)), 2);

  if abs(v_do_rozl) < 0.01 then
    delete from trips where odczyt_id = o.id and korekta;
    perform przelicz_licznik_pojazdu(o.vehicle_id);
    return jsonb_build_object('rozlozono', 0, 'tras', 0, 'powod', 'roznica ponizej 0,01 km');
  end if;

  create temp table if not exists _pula (id uuid, km numeric, waga numeric) on commit drop;
  delete from _pula;
  insert into _pula (id, km) select id, km from _do_odczytu where teren and km > 0;

  select coalesce(sum(km), 0) into v_pula from _pula;
  v_pojemnosc := v_pula * case when v_do_rozl < 0 then c_max_ujemna else c_max_dodatnia end;

  if v_pula <= 0 then
    raise exception 'Brak przejazdow po terenie zakladu przed odczytem - roznicy % km nie ma '
                    'na czym rozlozyc.', v_do_rozl
      using errcode = 'check_violation';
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

  select round(o.stan - (coalesce(v_log.stan_licznika_poczatek, 0)
    + coalesce((select sum(t.km) from trips t join _do_odczytu d on d.id = t.id), 0)), 2)
    into v_reszta;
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

create or replace function public.odczyt_zamykajacy(p_log_id uuid)
returns odczyty_licznika
language plpgsql
stable security definer
set search_path to 'public'
as $function$
declare
  o odczyty_licznika;
begin
  select ol.* into o
  from odczyty_licznika ol
  join monthly_logs ml on ml.id = p_log_id
  where ol.vehicle_id = ml.vehicle_id
    and ol.rodzaj = 'koniec_miesiaca'
    and ol.data_odczytu = (make_date(ml.rok, ml.miesiac, 1) + interval '1 month - 1 day')::date
  limit 1;
  if o.id is not null and auth.uid() is not null and not jest_administratorem() then
    o.stan_wyliczony := null;
    o.korekta_km := null;
  end if;
  return o;
end $function$;
