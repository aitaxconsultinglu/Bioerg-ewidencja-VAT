-- Zdjecie licznika przestaje byc obowiazkowe (decyzja klienta 29.11.2026).
--
-- Do wyslania ewidencji za listopad 2026 i pozniej wymagamy odczytu zamykajacego miesiac
-- (data ostatniego dnia miesiaca, stan z deski rozdzielczej) z godzina odczytu.
-- Zdjecie licznika mozna dolaczyc dodatkowo, ale jego brak nie blokuje wysylki.
-- Wersja z 18.11.2026 odmawiala wyslania bez zdjecia - ten warunek usuwamy.

create or replace function public.wymus_odczyt_licznika()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  o odczyty_licznika;
begin
  if new.status = 'wyslana_do_akceptacji' and old.status is distinct from new.status then
    if new.podpis_imie_nazwisko is null or btrim(new.podpis_imie_nazwisko) = '' then
      raise exception 'Ewidencja musi byc podpisana imieniem i nazwiskiem kierownika.'
        using errcode = 'check_violation';
    end if;

    if (new.rok, new.miesiac) < (2026, 11) then
      if new.stan_licznika_koniec_rzeczywisty is null then
        raise exception 'Wpisz faktyczny stan licznika pojazdu na koniec miesiaca - bez tego '
                        'ewidencji nie da sie wyslac do akceptacji.'
          using errcode = 'check_violation';
      end if;
      return new;
    end if;

    o := odczyt_zamykajacy(new.id);

    if o.id is null then
      raise exception 'Brak odczytu licznika na ostatni dzien miesiaca. Wpisz go w panelu '
                      '"Odczyt licznika" na gorze ewidencji: data ostatniego dnia miesiaca, '
                      'godzina odczytu i stan z deski rozdzielczej, rodzaj "Stan na koniec miesiaca".'
        using errcode = 'check_violation';
    end if;

    if o.godzina_odczytu is null then
      raise exception 'Uzupelnij godzine odczytu licznika - o ktorej spisano stan z deski '
                      'rozdzielczej.'
        using errcode = 'check_violation';
    end if;
  end if;
  return new;
end $function$;

revoke all on function public.wymus_odczyt_licznika() from public, anon, authenticated;
