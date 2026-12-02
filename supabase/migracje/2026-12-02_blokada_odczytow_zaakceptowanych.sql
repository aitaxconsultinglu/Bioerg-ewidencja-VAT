-- Odczytu licznika z miesiaca, ktorego ewidencja jest juz zaakceptowana, nie wpisuje ani nie
-- zmienia nikt poza administratorem (2.12.2026).
--
-- PRZYCZYNA: 1.12.2026 kierownik wpisywal stan z 30.11 w panelu ewidencji PAZDZIERNIKOWEJ
-- (listopadowej jeszcze nie bylo), gdzie domyslna data to 31.10. Zapis "on conflict" nadpisal
-- prawdziwy odczyt z 31.10 jednego z aut (o 162 km), a porownanie listopada pokazalo
-- falszywe -173 km. Zaakceptowany miesiac to zamkniety dokument - jego odczyt jest baza
-- dla nastepnego miesiaca i nie moze sie zmieniac po cichu.

create or replace function public.zapisz_odczyt_licznika(
  p_vehicle_id uuid, p_data date, p_stan numeric, p_uwaga text default null,
  p_godzina time default null, p_rodzaj text default null, p_zdjecie text default null,
  p_zdjecie_wykonano timestamptz default null)
returns jsonb
language plpgsql security definer
set search_path to 'public'
as $function$
declare
  v_profil record;
  v_wolno  boolean;
  v_wynik  record;
  v_rodzaj text;
  v_widzi  boolean;
begin
  select id, imie_nazwisko into v_profil from profiles where id = auth.uid();
  if v_profil.id is null then
    raise exception 'Brak profilu zalogowanego uzytkownika.' using errcode = 'check_violation';
  end if;

  select jest_ksiegowoscia()
         or exists (select 1 from vehicles v
                    where v.id = p_vehicle_id and v.kierownik_id = auth.uid())
    into v_wolno;
  if not v_wolno then
    raise exception 'Mozesz wpisywac odczyty licznika wylacznie dla swoich pojazdow.'
      using errcode = 'insufficient_privilege';
  end if;

  if p_data > current_date then
    raise exception 'Data odczytu nie moze byc z przyszlosci.' using errcode = 'check_violation';
  end if;
  if p_data = current_date and p_godzina is not null
     and p_godzina > (now() at time zone 'Europe/Warsaw')::time then
    raise exception 'Godzina odczytu nie moze byc z przyszlosci.' using errcode = 'check_violation';
  end if;
  if p_stan is null or p_stan < 0 then
    raise exception 'Stan licznika musi byc liczba nieujemna.' using errcode = 'check_violation';
  end if;
  if p_stan <> trunc(p_stan) then
    raise exception 'Stan licznika podaj w pelnych kilometrach, tak jak pokazuje go licznik '
                    'w aucie (bez czesci po przecinku).'
      using errcode = 'check_violation';
  end if;

  v_rodzaj := coalesce(nullif(btrim(coalesce(p_rodzaj, '')), ''), 'kontrolny');
  if v_rodzaj not in ('kontrolny', 'koniec_miesiaca') then
    raise exception 'Nieznany rodzaj odczytu: %', v_rodzaj using errcode = 'check_violation';
  end if;

  if not jest_administratorem() and exists (
       select 1 from monthly_logs ml
       where ml.vehicle_id = p_vehicle_id and ml.status = 'zaakceptowana'
         and ml.rok = extract(year from p_data)::smallint
         and ml.miesiac = extract(month from p_data)::smallint) then
    raise exception 'Ewidencja za ten miesiac jest juz zaakceptowana - odczytu z dnia % nie mozna '
                    'wpisac ani zmienic. Stan na koniec biezacego miesiaca wpisz z data jego '
                    'ostatniego dnia.', to_char(p_data, 'DD.MM.YYYY')
      using errcode = 'check_violation';
  end if;

  insert into odczyty_licznika (vehicle_id, data_odczytu, godzina_odczytu, stan, rodzaj,
                                uwaga, wpisal, wpisal_nazwa,
                                zdjecie_sciezka, zdjecie_wykonano, zdjecie_dodano)
  values (p_vehicle_id, p_data, p_godzina, p_stan, v_rodzaj,
          nullif(btrim(coalesce(p_uwaga, '')), ''),
          v_profil.id, coalesce(v_profil.imie_nazwisko, ''),
          nullif(btrim(coalesce(p_zdjecie, '')), ''), p_zdjecie_wykonano,
          case when nullif(btrim(coalesce(p_zdjecie, '')), '') is not null then now() end)
  on conflict (vehicle_id, data_odczytu) do update
    set stan = excluded.stan,
        godzina_odczytu = excluded.godzina_odczytu,
        rodzaj = excluded.rodzaj,
        uwaga = excluded.uwaga,
        wpisal = excluded.wpisal,
        wpisal_nazwa = excluded.wpisal_nazwa,
        zdjecie_sciezka = coalesce(excluded.zdjecie_sciezka, odczyty_licznika.zdjecie_sciezka),
        zdjecie_wykonano = coalesce(excluded.zdjecie_wykonano, odczyty_licznika.zdjecie_wykonano),
        zdjecie_dodano = coalesce(excluded.zdjecie_dodano, odczyty_licznika.zdjecie_dodano);

  perform nalicz_odczyty_pojazdu(p_vehicle_id);

  select wynik, stan_wyliczony, korekta_km, rodzaj into v_wynik
  from odczyty_licznika where vehicle_id = p_vehicle_id and data_odczytu = p_data;

  v_widzi := jest_administratorem();
  return jsonb_build_object(
    'wynik', v_wynik.wynik,
    'rodzaj', v_wynik.rodzaj,
    'stan_wyliczony', case when v_widzi then to_jsonb(v_wynik.stan_wyliczony) else 'null'::jsonb end,
    'korekta_km', case when v_widzi then to_jsonb(v_wynik.korekta_km) else 'null'::jsonb end
  );
end $function$;
