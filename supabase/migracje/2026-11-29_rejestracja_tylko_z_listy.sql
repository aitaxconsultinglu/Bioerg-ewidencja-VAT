-- Konto moze powstac WYLACZNIE dla adresu z listy dostepu (uprawnienia_startowe), ktora
-- wypelnia ksiegowosc w aplikacji. Publiczna rejestracja w Supabase Auth byla wlaczona
-- (audyt 29.11.2026): kazdy znajacy jawny adres projektu mogl zalozyc konto z rola
-- kierownika. Blad w wyzwalaczu wycofuje zalozenie konta w auth.users.
create or replace function public.obsluz_nowego_uzytkownika()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_seed public.uprawnienia_startowe%rowtype;
begin
  select * into v_seed from public.uprawnienia_startowe where lower(email) = lower(new.email);
  if v_seed.email is null then
    raise exception 'Rejestracja jest zamknieta - konta zaklada ksiegowosc w aplikacji.'
      using errcode = 'insufficient_privilege';
  end if;

  insert into public.profiles (id, email, imie_nazwisko, rola)
  values (new.id, new.email, coalesce(v_seed.imie_nazwisko, split_part(new.email, '@', 1)), v_seed.rola)
  on conflict (id) do nothing;

  update public.vehicles set kierownik_id = new.id
  where kierownik_email = new.email and kierownik_id is null;

  return new;
end $function$;
