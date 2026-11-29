-- Ochrona pol ewidencji przed zmiana z pominieciem aplikacji (audyt bezpieczenstwa 29.11.2026).
--
-- PROBLEM. Polityki RLS mowia, KTORE wiersze uzytkownik moze zmieniac, ale nie KTORE POLA.
-- Test na produkcji (w wycofanej transakcji) pokazal, ze zalogowany kierownik, wysylajac
-- zapytanie wprost do API (klucz publishable jest jawny w paczce strony), mogl:
--   - sam zaakceptowac swoja ewidencje i wpisac podpis ksiegowosci,
--   - zmienic kilometry i daty z GPS, km_gps, znacznik korekty,
--   - zmienic stany licznika ewidencji.
-- Aplikacja tego nie umozliwia, ale przejete konto kierownika (phishing, wyciek hasla)
-- wystarczalo do sfalszowania dokumentu VAT.
--
-- ROZWIAZANIE. Wyzwalacz BEFORE UPDATE sprawdza, ktore pola zmienia bezposrednie zapytanie
-- z API (current_user = 'authenticated'). Funkcje bazy SECURITY DEFINER (zapis odczytu,
-- rozklad roznicy, przeliczenie licznika) dzialaja jako wlasciciel i nie sa ograniczane;
-- potok i funkcje brzegowe dzialaja jako service_role - tez nie. Administrator moze
-- wszystko (decyzja klienta 3.11.2026).

create or replace function public.ochrona_pol_ewidencji()
returns trigger
language plpgsql
set search_path to 'public'
as $function$
declare
  v_ks boolean;
begin
  if current_user <> 'authenticated' or jest_administratorem() then
    return new;
  end if;
  v_ks := jest_ksiegowoscia();

  -- Pola systemowe: ustawia je potok i funkcje bazy, nigdy uzytkownik.
  if new.vehicle_id is distinct from old.vehicle_id
     or new.rok is distinct from old.rok
     or new.miesiac is distinct from old.miesiac
     or new.dzien_rozpoczecia_ewidencji is distinct from old.dzien_rozpoczecia_ewidencji
     or new.stan_rozpoczecia_ewidencji is distinct from old.stan_rozpoczecia_ewidencji
     or new.stan_licznika_poczatek is distinct from old.stan_licznika_poczatek
     or new.stan_licznika_koniec is distinct from old.stan_licznika_koniec
     or new.powiadomienie_wyslane_at is distinct from old.powiadomienie_wyslane_at
     or new.last_reminder_sent_at is distinct from old.last_reminder_sent_at
     or new.utworzono is distinct from old.utworzono then
    raise exception 'Tych danych ewidencji nie mozna zmieniac recznie.'
      using errcode = 'insufficient_privilege';
  end if;

  if not v_ks then
    -- Kierownik: tylko wlasny podpis, wyslanie do akceptacji i (stary tryb) licznik.
    if new.akceptacja_imie_nazwisko is distinct from old.akceptacja_imie_nazwisko
       or new.akceptacja_at is distinct from old.akceptacja_at
       or new.akceptacja_by is distinct from old.akceptacja_by
       or new.pdf_path is distinct from old.pdf_path
       or (new.komentarz_ksiegowosci is distinct from old.komentarz_ksiegowosci
           and new.komentarz_ksiegowosci is not null) then
      raise exception 'Akceptacje i uwagi do ewidencji wpisuje wylacznie ksiegowosc.'
        using errcode = 'insufficient_privilege';
    end if;
    if new.podpis_by is distinct from old.podpis_by and new.podpis_by is distinct from auth.uid() then
      raise exception 'Ewidencje mozna podpisac tylko wlasnym kontem.'
        using errcode = 'insufficient_privilege';
    end if;
    if new.status is distinct from old.status and not (
         old.status in ('wygenerowana', 'w_edycji', 'odeslana_do_poprawki')
         and new.status in ('w_edycji', 'wyslana_do_akceptacji')) then
      raise exception 'Kierownik moze tylko edytowac ewidencje i wyslac ja do akceptacji.'
        using errcode = 'insufficient_privilege';
    end if;
  end if;
  return new;
end $function$;

revoke all on function public.ochrona_pol_ewidencji() from public, anon;

drop trigger if exists trg_ochrona_pol_ewidencji on public.monthly_logs;
create trigger trg_ochrona_pol_ewidencji
  before update on public.monthly_logs
  for each row execute function public.ochrona_pol_ewidencji();


-- Trasy: kierownik i ksiegowosc zmieniaja wylacznie cel, skad, dokad i kierowce.
-- Kilometry, daty, godziny i slady korekt to dane z GPS / z rozkladu licznika - recznie
-- poprawia je tylko administrator.
create or replace function public.ochrona_pol_tras()
returns trigger
language plpgsql
set search_path to 'public'
as $function$
begin
  if current_user <> 'authenticated' or jest_administratorem() then
    return new;
  end if;
  if new.log_id is distinct from old.log_id
     or new.lp is distinct from old.lp
     or new.data_wyjazdu is distinct from old.data_wyjazdu
     or new.km is distinct from old.km
     or new.pewnosc is distinct from old.pewnosc
     or new.cel_zrodlowy is distinct from old.cel_zrodlowy
     or new.skad_zrodlowy is distinct from old.skad_zrodlowy
     or new.dokad_zrodlowy is distinct from old.dokad_zrodlowy
     or new.utworzono is distinct from old.utworzono
     or new.korekta is distinct from old.korekta
     or new.odczyt_id is distinct from old.odczyt_id
     or new.godzina_od is distinct from old.godzina_od
     or new.godzina_do is distinct from old.godzina_do
     or new.km_gps is distinct from old.km_gps
     or new.korekta_z_odczytu is distinct from old.korekta_z_odczytu then
    raise exception 'Date, godziny i kilometry z GPS moze poprawic tylko administrator.'
      using errcode = 'insufficient_privilege';
  end if;
  return new;
end $function$;

revoke all on function public.ochrona_pol_tras() from public, anon;

drop trigger if exists trg_ochrona_pol_tras on public.trips;
create trigger trg_ochrona_pol_tras
  before update on public.trips
  for each row execute function public.ochrona_pol_tras();
