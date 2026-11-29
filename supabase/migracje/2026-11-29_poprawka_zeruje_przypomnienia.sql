-- Odeslanie do poprawki liczy sie jak wyslane przypomnienie (29.11.2026).
-- Kierownik dostaje wtedy od razu mail z komentarzem ksiegowosci (powiadomienie-poprawka),
-- a przypomnienia liczyly odstep od poprzedniego przypomnienia - wiec nastepnego ranka
-- szlo drugie "Pilne: ... odeslana do poprawki" o tym samym (20.11 i 25.11).
-- Ustawiamy znacznik w chwili odeslania: pierwsze przypomnienie dopiero po 2 dniach.
create or replace function public.poprawka_zeruje_przypomnienia()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
begin
  if new.status = 'odeslana_do_poprawki' and old.status is distinct from new.status then
    new.last_reminder_sent_at := now();
  end if;
  return new;
end $function$;

revoke all on function public.poprawka_zeruje_przypomnienia() from public, anon, authenticated;

drop trigger if exists trg_poprawka_zeruje_przypomnienia on public.monthly_logs;
create trigger trg_poprawka_zeruje_przypomnienia
  before update on public.monthly_logs
  for each row execute function public.poprawka_zeruje_przypomnienia();
