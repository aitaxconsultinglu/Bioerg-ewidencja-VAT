import { useCallback, useEffect, useState } from 'react'
import { supabase } from '@/lib/supabase'
import type { OdczytLicznika, Profil, RodzajOdczytu, WynikOdczytu } from '@/lib/types'
import { MIESIACE_PL, dataGodzinaPL, dataPL, formatujKm, licznik } from '@/lib/format'
import { dataISOPL, godzinaPL, kiedyZrobionoZdjecie } from '@/lib/exif'
import { cn } from '@/lib/utils'
import { Button } from './ui/button'

interface Props {
  vehicleId: string
  nrRejestracyjny: string
  /** Okres ewidencji, w której panel jest osadzony - wyznacza domyślną datę odczytu. */
  rok: number
  miesiac: number
  profil: Profil
  /** Wywoływane po każdej zmianie, która mogła ruszyć trasy albo stany licznika -
   *  widok ewidencji musi się wtedy przeładować. */
  poZmianie: () => void | Promise<void>
  /** Ewidencja zaakceptowana - jej miesiac jest zamkniety, odczytu z niego nie da sie juz
   *  wpisac (poza administratorem). Panel podpowiada wtedy koniec ostatniego zakonczonego
   *  miesiaca, a nie date tej ewidencji: 1.12.2026 kierownik wpisywal stan z 30.11 w panelu
   *  pazdziernika i nadpisal prawdziwy odczyt z 31.10. */
  zamknieta?: boolean
}

/** Dzisiejsza data w strefie polskiej, w formacie dla <input type="date">.
 *
 *  Nie `new Date().toISOString()`: ten zwraca UTC, więc po 23:00 czasu polskiego
 *  podpowiadałby dzień wcześniejszy. Kierownik wpisujący odczyt wieczorem dostałby
 *  domyślnie wczorajszą datę i niczego by nie zauważył. */
function dzisiajPL() {
  return new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Europe/Warsaw', year: 'numeric', month: '2-digit', day: '2-digit',
  }).format(new Date())
}

/** Nazwa miesiąca małą literą - do wplecenia w zdanie. MIESIACE_PL są z wielkiej. */
function nazwaMiesiaca(miesiac: number) {
  return (MIESIACE_PL[miesiac - 1] ?? String(miesiac)).toLocaleLowerCase('pl')
}

function ostatniDzienMiesiaca(rok: number, miesiac: number) {
  const d = new Date(Date.UTC(rok, miesiac, 0))
  return d.toISOString().slice(0, 10)
}

/** Domyślna data odczytu: ostatni dzień miesiąca TEJ ewidencji, nie dzisiaj.
 *
 *  DLACZEGO. Korekta trafia do ewidencji za miesiąc, z którego pochodzi DATA odczytu.
 *  Kierownik zamykający październik odczytuje licznik 2 listopada i naturalnie wpisuje
 *  2 listopada - a wtedy korekta ląduje w listopadzie, którego ewidencji jeszcze nie ma,
 *  październik zostaje nietknięty i wysyłka do akceptacji nadal jest zablokowana.
 *  Dokładnie to zgłosił kierownik 3.11.2026. Podpowiadamy więc koniec miesiąca ewidencji,
 *  a gdy ten miesiąc jeszcze trwa - dzisiaj, bo przyszłej daty baza nie przyjmie. */
/** Ostatni dzien ostatniego ZAKONCZONEGO miesiaca (dzis, gdy dzis jest ostatni dzien). */
function koniecOstatniegoMiesiaca() {
  const dzis = dzisiajPL()
  const r = Number(dzis.slice(0, 4))
  const m = Number(dzis.slice(5, 7))
  const tenMiesiac = ostatniDzienMiesiaca(r, m)
  if (tenMiesiac === dzis) return dzis
  return m === 1 ? ostatniDzienMiesiaca(r - 1, 12) : ostatniDzienMiesiaca(r, m - 1)
}

function domyslnaData(rok: number, miesiac: number) {
  const koniec = ostatniDzienMiesiaca(rok, miesiac)
  const dzis = dzisiajPL()
  return koniec < dzis ? koniec : dzis
}

/** Czy ten dzień jest ostatnim dniem swojego miesiąca - tylko do podpowiedzi. */
function toKoniecMiesiaca(data: string) {
  if (data === '') return false
  return data === ostatniDzienMiesiaca(Number(data.slice(0, 4)), Number(data.slice(5, 7)))
}

/** Bieżąca godzina w strefie polskiej, 'HH:MM' - do ograniczenia pola godziny, gdy
 *  odczyt jest z dzisiaj. Baza odrzuca godzinę z przyszłości. */
function terazPL() {
  return new Intl.DateTimeFormat('pl-PL', {
    timeZone: 'Europe/Warsaw', hour: '2-digit', minute: '2-digit', hour12: false,
  }).format(new Date())
}

const OPIS_WYNIKU: Record<WynikOdczytu, { tekst: string; klasa: string }> = {
  kontrolny: {
    tekst: 'kontrolny - bez zmian w ewidencji',
    klasa: 'bg-slate-100 text-slate-700 ring-slate-300',
  },
  zgodny: {
    tekst: 'zgodny z ewidencją',
    klasa: 'bg-green-50 text-green-800 ring-green-300',
  },
  skorygowany: {
    tekst: 'naniesiono korektę',
    klasa: 'bg-blue-50 text-blue-800 ring-blue-300',
  },
  oczekuje: {
    tekst: 'czeka na dane GPS',
    klasa: 'bg-slate-100 text-slate-600 ring-slate-300',
  },
  zablokowany: {
    tekst: 'ewidencja zaakceptowana',
    klasa: 'bg-amber-50 text-amber-800 ring-amber-400',
  },
  rozlozony: {
    tekst: 'różnicę rozłożono na trasy',
    klasa: 'bg-blue-50 text-blue-800 ring-blue-300',
  },
  brak_bazy: {
    tekst: 'brak odczytu z poprz. miesiąca - bez porównania',
    klasa: 'bg-slate-100 text-slate-600 ring-slate-300',
  },
  do_wyjasnienia: {
    tekst: 'różnica do wyjaśnienia - dokument bez zmian',
    klasa: 'bg-amber-50 text-amber-800 ring-amber-400',
  },
}

/** Odczyty licznika pojazdu i korekty, które z nich wynikają.
 *
 *  Po co osobny panel, a nie jedno pole w ewidencji: odczyt należy do POJAZDU i może
 *  dotyczyć dnia z dowolnego miesiąca, także takiego, którego danych GPS jeszcze nie ma.
 *  Kierownik wpisuje go „od czasu do czasu”, a każda ewidencja bierze z tej listy to,
 *  co dotyczy jej okresu.
 *
 *  Zapis idzie przez funkcję bazy `zapisz_odczyt_licznika`, bo sam wiersz to połowa
 *  roboty: druga połowa to naliczenie pozycji korekcyjnej i przeliczenie stanów licznika
 *  w kolejnych miesiącach. Tabela nie ma polityki INSERT właśnie dlatego, żeby nie dało
 *  się zapisać odczytu bez tych dwóch kroków. */
export function OdczytyLicznika({
  vehicleId, nrRejestracyjny, rok, miesiac, profil, poZmianie, zamknieta = false,
}: Props) {
  const [odczyty, setOdczyty] = useState<OdczytLicznika[]>([])
  const [data, setData] = useState(() =>
    zamknieta && !profil.administrator ? koniecOstatniegoMiesiaca() : domyslnaData(rok, miesiac))
  const [godzina, setGodzina] = useState('')
  // Domyślnie „stan na koniec miesiąca” (decyzja klienta 29.11.2026). Od listopada 2026
  // odczyt na ostatni dzień miesiąca jest obowiązkowy i to po niego kierownik przychodzi
  // do tego panelu niemal zawsze - przy domyślnym „zwykłym odczycie” zapisywał odczyt,
  // który nie zamykał miesiąca, i nie mógł potem wysłać ewidencji. Żeby ten domyślny
  // wybór nie zamknął miesiąca przypadkową datą, zapis sprawdza, że data to ostatni
  // dzień miesiąca (patrz zapisz).
  const [rodzaj, setRodzaj] = useState<RodzajOdczytu>('koniec_miesiaca')
  const [stan, setStan] = useState('')
  const [zdjecie, setZdjecie] = useState<File | null>(null)
  const [zdjecieWykonano, setZdjecieWykonano] = useState<Date | null>(null)
  const [zdjecieBezExif, setZdjecieBezExif] = useState(false)
  const [uwaga, setUwaga] = useState('')
  const [zajety, setZajety] = useState(false)
  const [blad, setBlad] = useState<string | null>(null)
  const [komunikat, setKomunikat] = useState<string | null>(null)
  const [rozwinieta, setRozwinieta] = useState(false)

  const wczytaj = useCallback(async () => {
    // Kolumny porównania pobiera tylko administrator. Ukrycie ich wyłącznie w widoku
    // zostawiałoby je w odpowiedzi API - a chodzi o to, żeby kierownik ich nie miał,
    // a nie o to, żeby ich nie wyświetlać.
    const kolumny = profil.administrator
      ? '*'
      : 'id, vehicle_id, data_odczytu, godzina_odczytu, stan, rodzaj, uwaga, '
        + 'wpisal_nazwa, wynik, utworzono, zdjecie_sciezka, zdjecie_wykonano, zdjecie_dodano'
    const { data: o } = await supabase
      .from('odczyty_licznika').select(kolumny)
      .eq('vehicle_id', vehicleId)
      .order('data_odczytu', { ascending: false })
    setOdczyty((o ?? []) as unknown as OdczytLicznika[])
  }, [vehicleId, profil.administrator])

  useEffect(() => { void wczytaj() }, [wczytaj])

  /** Wybór zdjęcia: czytamy z niego godzinę wykonania i podpowiadamy nią datę i godzinę
   *  odczytu. Zdjęcie przesłane komunikatorem zwykle nie ma już danych EXIF - mówimy
   *  o tym wprost, zamiast po cichu zostawiać puste pole. */
  async function wybierzZdjecie(plik: File | null) {
    setZdjecie(plik)
    setZdjecieWykonano(null)
    setZdjecieBezExif(false)
    if (!plik) return
    const w = await kiedyZrobionoZdjecie(plik)
    if (!w) { setZdjecieBezExif(true); return }
    setZdjecieWykonano(w.kiedy)
    const dzien = dataISOPL(w.kiedy)
    if (dzien <= dzisiajPL()) setData(dzien)
    setGodzina(godzinaPL(w.kiedy))
  }

  async function zapisz() {
    const tekst = stan.trim().replace(',', '.')
    if (tekst === '' || !Number.isFinite(Number(tekst)) || Number(tekst) < 0) {
      setBlad('Stan licznika musi być liczbą nieujemną, np. 209465.')
      return
    }
    // Licznik w aucie pokazuje pełne kilometry. Część dziesiętna znaczy, że liczba
    // została skądś przepisana - w październiku sześć ewidencji podpisano wartością
    // z setnymi, czyli wprost przeniesioną z ekranu aplikacji.
    if (!Number.isInteger(Number(tekst))) {
      setBlad('Podaj stan licznika w pełnych kilometrach, tak jak pokazuje go licznik '
            + 'w aucie - bez części po przecinku.')
      return
    }
    if (!data) {
      setBlad('Podaj dzień, w którym odczytałeś licznik.')
      return
    }
    // Godzina jest obowiązkowa: bez niej porównanie z GPS obejmuje cały dzień, razem
    // z kursami wykonanymi już po spisaniu licznika. Zdjęcie jest opcjonalne.
    if (!godzina) {
      setBlad('Podaj godzinę odczytu licznika.')
      return
    }
    if (rodzaj !== 'kontrolny' && rodzaj !== 'koniec_miesiaca') {
      setBlad('Wybierz rodzaj odczytu.')
      return
    }
    // „Stan na koniec miesiąca” jest wyborem domyślnym, więc pilnujemy, żeby nie zamknął
    // miesiąca odczytem z innego dnia - np. kontrolnym spisanym w połowie miesiąca.
    if (rodzaj === 'koniec_miesiaca' && !toKoniecMiesiaca(data)) {
      setBlad(`Stan na koniec miesiąca podaje się z datą ostatniego dnia miesiąca `
            + `(np. ${dataPL(ostatniDzienMiesiaca(Number(data.slice(0, 4)), Number(data.slice(5, 7))))}). `
            + 'Jeśli to odczyt z innego dnia, w polu „Rodzaj odczytu” wybierz „Zwykły odczyt”.')
      return
    }
    setZajety(true)
    setBlad(null)
    setKomunikat(null)

    // Zdjęcie idzie do magazynu PRZED zapisem odczytu - gdyby wysyłka się nie udała,
    // nie chcemy odczytu, który wskazuje na nieistniejący plik.
    let sciezkaZdjecia: string | null = null
    if (zdjecie) {
      const rozszerzenie = (zdjecie.name.split('.').pop() || 'jpg').toLowerCase()
      sciezkaZdjecia = `${vehicleId}/${data}.${rozszerzenie}`
      const { error: bladWysylki } = await supabase.storage
        .from('odczyty')
        .upload(sciezkaZdjecia, zdjecie, { contentType: zdjecie.type, upsert: true })
      if (bladWysylki) {
        setZajety(false)
        setBlad(`Nie udało się wysłać zdjęcia licznika: ${bladWysylki.message}`)
        return
      }
    }

    const { data: wynik, error } = await supabase.rpc('zapisz_odczyt_licznika', {
      p_vehicle_id: vehicleId,
      p_data: data,
      p_stan: Number(tekst),
      p_uwaga: uwaga.trim() || null,
      // Pusta godzina to null, nie '': brak godziny znaczy „odczyt dotyczy całego dnia”
      // i tak właśnie liczy to baza.
      p_godzina: godzina || null,
      p_rodzaj: rodzaj,
      p_zdjecie: sciezkaZdjecia,
      p_zdjecie_wykonano: zdjecieWykonano ? zdjecieWykonano.toISOString() : null,
    })
    setZajety(false)
    if (error) { setBlad(error.message); return }

    const w = wynik as {
      wynik: WynikOdczytu; stan_wyliczony: number | null; korekta_km: number | null
    }
    setStan('')
    setGodzina('')
    setRodzaj('koniec_miesiaca')
    setZdjecie(null)
    setZdjecieWykonano(null)
    setZdjecieBezExif(false)
    setUwaga('')
    setKomunikat(opisZapisu(w))
    await wczytaj()
    // Korekta to nowa pozycja w tabeli tras i inny stan licznika - widok ewidencji
    // musi się przeładować, inaczej pokazywałby dane sprzed korekty.
    await poZmianie()
  }

  function opisZapisu(w: {
    wynik: WynikOdczytu; stan_wyliczony: number | null; korekta_km: number | null
  }) {
    const roznica = w.korekta_km === null ? null : Math.abs(w.korekta_km)

    // Kierownik dostaje potwierdzenie, a nie wyklad o tym, jak dziala dokument.
    if (prosty) {
      switch (w.wynik) {
        case 'zablokowany':
          return 'Stan licznika zapisany. Ewidencja za ten miesiąc jest już zatwierdzona '
               + '- zgłoś to księgowości.'
        case 'skorygowany':
          return 'Stan licznika zapisany. Ewidencja została dopasowana do licznika.'
        default:
          return 'Stan licznika zapisany.'
      }
    }

    switch (w.wynik) {
      case 'kontrolny':
        // Rozbieżność widzi wyłącznie administrator - patrz pokazujRoznice.
        if (!pokazujRoznice) {
          return 'Odczyt kontrolny zapisany. W ewidencji nic się nie zmienia - '
               + 'to tylko zapis stanu licznika na ten dzień.'
        }
        return roznica === null || roznica < 1
          ? `Odczyt kontrolny zapisany. Ewidencja pokazuje na ten moment `
            + `${licznik(w.stan_wyliczony)} km - zgadza się z licznikiem.`
          : `Odczyt kontrolny zapisany. Ewidencja pokazuje na ten moment `
            + `${licznik(w.stan_wyliczony)} km, czyli `
            + `${formatujKm(roznica)} km ${(w.korekta_km ?? 0) > 0 ? 'mniej' : 'więcej'} `
            + 'niż licznik. Dokument zostaje bez zmian - rozbieżność zamknie dopiero '
            + 'odczyt na koniec miesiąca.'
      case 'zgodny':
        return `Odczyt zgodny z ewidencją${roznica !== null ? ` (różnica ${formatujKm(roznica)} km, poniżej progu korekty)` : ''}.`
      case 'skorygowany':
        return `Z ewidencji wychodziło ${licznik(w.stan_wyliczony)} km. Dopisano pozycję `
             + `korekcyjną ${w.korekta_km !== null && w.korekta_km > 0 ? '+' : ''}`
             + `${formatujKm(w.korekta_km ?? 0)} km, żeby stan licznika zgadzał się z pojazdem.`
      case 'oczekuje':
        // Normalna sytuacja dla odczytu z BIEŻĄCEGO miesiąca: ewidencję generuje się
        // pierwszego dnia następnego, więc cotygodniowe odczyty czekają tu do końca
        // miesiąca i przeliczają się same po wgraniu danych.
        return 'Odczyt zapisany. Ewidencji za ten miesiąc jeszcze nie ma - porównanie '
             + 'z GPS naliczy się samo po wgraniu danych, pierwszego dnia następnego '
             + 'miesiąca.'
      case 'zablokowany':
        return 'Odczyt zapisany, ale ewidencja za ten miesiąc jest już zaakceptowana. '
             + 'Korektę może nanieść tylko administrator.'
      case 'rozlozony':
        if (!pokazujRoznice) return 'Stan licznika na koniec miesiąca zapisany.'
        return `Odczyt zapisany. Różnicę ${roznica !== null ? formatujKm(roznica) + ' km ' : ''}`
             + 'rozłożono na przejazdy po terenie zakładu.'
      case 'do_wyjasnienia':
        if (!pokazujRoznice) return 'Stan licznika na koniec miesiąca zapisany.'
        return `Odczyt zapisany. Różnica ${roznica !== null ? formatujKm(roznica) + ' km ' : ''}`
             + 'jest zbyt duża albo nie da się jej rozłożyć - dokument zostaje bez zmian, '
             + 'sprawdź odczyt.'
      case 'brak_bazy':
        return 'Odczyt zapisany. Nie ma odczytu z końca poprzedniego miesiąca, więc różnicy '
             + 'z GPS nie porównano - ten odczyt będzie bazą dla kolejnego miesiąca.'
    }
  }

  /** Zdjęcia leżą w prywatnym kubelku - otwieramy je przez adres podpisany na minutę,
   *  żeby nie dało się ich rozesłać linkiem. */
  async function pokazZdjecie(sciezka: string) {
    const { data: link, error } = await supabase.storage
      .from('odczyty').createSignedUrl(sciezka, 60)
    if (error || !link) { setBlad('Nie udało się otworzyć zdjęcia.'); return }
    window.open(link.signedUrl, '_blank', 'noopener')
  }

  /** Rozklada roznice miedzy licznikiem a GPS na trasy miesiaca, zamiast zostawiac ja
   *  osobnym wierszem "Korekta stanu licznika".
   *
   *  Ksiegowosc uznala taki wiersz 19.11.2026 za niedopuszczalny w ewidencji VAT
   *  i poprosila o rozlozenie tych kilometrow na trasy, najlepiej te po terenie zakladu.
   *  Ma to tez uzasadnienie merytoryczne: analiza sladow GPS pokazala, ze blad narasta
   *  wlasnie przy wolnej jezdzie po terenie, gdzie szum pozycji jest porownywalny
   *  z rzeczywistym przesunieciem. Baza odmawia rozlozenia, gdy roznica jest za duza -
   *  wtedy pokazujemy jej powod zamiast cicho nic nie robic. */
  async function rozloz(id: string) {
    setZajety(true)
    setBlad(null)
    setKomunikat(null)
    const { data: wynik, error } = await supabase.rpc('rozloz_korekte', { p_odczyt_id: id })
    setZajety(false)
    if (error) { setBlad(error.message); return }
    const w = wynik as { rozlozono: number; tras: number; pula: string } | null
    setKomunikat(w && w.tras > 0
      ? `Rozlozono ${formatujKm(w.rozlozono)} km na ${w.tras} tras (${w.pula}). `
        + 'Pozycja korekcyjna zniknela z ewidencji.'
      : 'Nie bylo czego rozkladac - ewidencja zgadza sie z licznikiem.')
    await wczytaj()
    await poZmianie()
  }

  async function usun(id: string) {
    setZajety(true)
    setBlad(null)
    const { error } = await supabase.rpc('usun_odczyt_licznika', { p_odczyt_id: id })
    setZajety(false)
    if (error) { setBlad(error.message); return }
    setKomunikat('Odczyt usunięty razem z jego pozycją korekcyjną.')
    await wczytaj()
    await poZmianie()
  }

  /** Etykieta wyniku w historii odczytow. To, czy GPS rozjechal sie z licznikiem (i czy
   *  roznice rozlozono), widzi tylko administrator - ksiegowosc dostaje neutralny opis. */
  function opisWyniku(w: WynikOdczytu) {
    const neutralny = { tekst: 'stan na koniec miesiąca', klasa: OPIS_WYNIKU.kontrolny.klasa }
    if (!pokazujRoznice && (w === 'rozlozony' || w === 'skorygowany' || w === 'zgodny'
        || w === 'brak_bazy' || w === 'do_wyjasnienia')) return neutralny
    return OPIS_WYNIKU[w] ?? neutralny
  }

  const ksiegowosc = profil.rola === 'ksiegowosc'
  /** Czy pokazywać, o ile odczyt rozjechał się z ewidencją.
   *
   *  Tylko administrator. Kierownik, który widzi różnicę w chwili wpisywania, ma
   *  naturalną pokusę „poprawić” odczyt tak, żeby się zgadzał - a wtedy cotygodniowa
   *  kontrola przestaje cokolwiek mierzyć i zostaje nam potwierdzenie własnych danych.
   *  Sam odczyt i jego zapis widzi normalnie, patrz PodsumowanieOdczytow. */
  const pokazujRoznice = profil.administrator === true
  /** Kierownik widzi wersję podstawową: co ma wpisać, i potwierdzenie, że zapisał.
   *
   *  Bez wyjaśnień, jak liczy się porównanie, co robi korekta i po co jest cotygodniowa
   *  kontrola - to mechanika dokumentu, nie jego praca (decyzja klienta 6.11.2026).
   *  Księgowość i administrator prowadzą ten dokument, więc u nich zostaje pełny opis. */
  const prosty = profil.rola === 'kierownik' && !profil.administrator
  const ostatni = odczyty[0]
  const zamykaMiesiac = rodzaj === 'koniec_miesiaca'
  // Data z ostatniego dnia miesiąca przy odczycie kontrolnym: najpewniej ktoś zamyka
  // miesiąc i nie zauważył pola rodzaju. Nie przestawiamy za niego - samo zamknięcie
  // dopisuje pozycję do dokumentu podatkowego i ma być świadome - ale pytamy wprost.
  const moznaZamknac = !zamykaMiesiac && toKoniecMiesiaca(data) && !prosty
  // Korekta trafia do ewidencji za miesiąc z DATY odczytu. Gdy data wypada poza
  // miesiącem tej ewidencji, mówimy o tym OD RAZU - inaczej kierownik zapisuje odczyt,
  // nic się nie zmienia i nie wie dlaczego.
  // Dotyczy to wyłącznie odczytu zamykającego miesiąc - kontrolny z definicji bywa
  // z dowolnego dnia i niczego nie przesuwa.
  const innyMiesiac = zamykaMiesiac && !prosty && data !== '' && (
    Number(data.slice(0, 4)) !== rok || Number(data.slice(5, 7)) !== miesiac
  )

  return (
    // Panel neutralny, nie w kolorach marki: te sa zarezerwowane na akcenty, a nie na
    // duze wypelnienia tla (patrz komentarz w tailwind.config.js).
    <div className="rounded-lg border border-slate-300 bg-slate-50 p-4">
      <div className="flex flex-wrap items-end gap-3">
        <div>
          <label className="block text-xs font-medium text-slate-700" htmlFor="odczyt-data">
            Dzień odczytu <span className="text-red-700">*</span>
          </label>
          <input
            id="odczyt-data"
            type="date"
            value={data}
            max={dzisiajPL()}
            onChange={(e) => setData(e.target.value)}
            className="mt-1 w-40 rounded-md border border-slate-300 px-3 py-2 text-sm focus:border-blekit focus:outline-none"
          />
        </div>
        <div>
          <label className="block text-xs font-medium text-slate-700" htmlFor="odczyt-godzina">
            Godzina odczytu <span className="text-red-700">*</span>
          </label>
          {/* Bez godziny odczyt porównuje się z całym dniem, więc kurs wykonany PO
              odczycie zawyża ewidencję. Przy aucie dojeżdżającym z kwatery to co tydzień
              ten sam, nieprawdziwy minus wielkości drogi powrotnej. */}
          <input
            id="odczyt-godzina"
            type="time"
            value={godzina}
            max={data === dzisiajPL() ? terazPL() : undefined}
            onChange={(e) => setGodzina(e.target.value)}
            className="mt-1 w-28 rounded-md border border-slate-300 px-3 py-2 text-sm tabular-nums focus:border-blekit focus:outline-none"
          />
        </div>
        <div>
          <label className="block text-xs font-medium text-slate-700" htmlFor="odczyt-stan">
            Stan licznika z deski rozdzielczej (km) <span className="text-red-700">*</span>
          </label>
          <input
            id="odczyt-stan"
            inputMode="decimal"
            value={stan}
            onChange={(e) => setStan(e.target.value)}
            placeholder="np. 209465"
            className="mt-1 w-48 rounded-md border border-slate-300 px-3 py-2 text-sm tabular-nums focus:border-blekit focus:outline-none"
          />
        </div>
        <div className="min-w-48 flex-1">
          <label className="block text-xs font-medium text-slate-700" htmlFor="odczyt-uwaga">
            Uwaga (opcjonalnie)
          </label>
          <input
            id="odczyt-uwaga"
            value={uwaga}
            onChange={(e) => setUwaga(e.target.value)}
            placeholder="np. odczyt przy wymianie opon"
            className="mt-1 w-full rounded-md border border-slate-300 px-3 py-2 text-sm focus:border-blekit focus:outline-none"
          />
        </div>
        <div>
          <label className="block text-xs font-medium text-slate-700" htmlFor="odczyt-zdjecie">
            Zdjęcie licznika (opcjonalnie)
          </label>
          <input
            id="odczyt-zdjecie"
            type="file"
            accept="image/*"
            capture="environment"
            onChange={(e) => void wybierzZdjecie(e.target.files?.[0] ?? null)}
            className="mt-1 w-56 rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs file:mr-2 file:rounded file:border-0 file:bg-slate-100 file:px-2 file:py-1 file:text-xs"
          />
        </div>
        <div>
          <label className="block text-xs font-medium text-slate-700" htmlFor="odczyt-rodzaj">
            Rodzaj odczytu <span className="text-red-700">*</span>
          </label>
          <select
            id="odczyt-rodzaj"
            value={rodzaj}
            onChange={(e) => setRodzaj(e.target.value as RodzajOdczytu)}
            className="mt-1 w-56 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm focus:border-blekit focus:outline-none"
          >
            {/* Etykiety bez objaśnień mechaniki - kierownik ma wybrać, czy to zwykły
                odczyt, czy stan na koniec miesiąca, a nie czytać, co się dzieje dalej. */}
            <option value="koniec_miesiaca">Stan na koniec miesiąca</option>
            <option value="kontrolny">Zwykły odczyt</option>
          </select>
        </div>
        <Button wariant="glowny" disabled={zajety} onClick={zapisz}>
          Zapisz odczyt licznika
        </Button>
      </div>

      <p className="mt-2 text-xs text-slate-600">
        Wpisz tu stan licznika {nrRejestracyjny} odczytany z deski rozdzielczej, razem
        z dniem i godziną odczytu. Pola oznaczone <span className="text-red-700">*</span>{' '}
        są obowiązkowe, zdjęcie licznika można dołączyć dodatkowo.
      </p>

      {/* Mechanika porownania z GPS - wylacznie dla administratora (decyzja klienta
          2.12.2026: roznice i dryf widzi tylko administrator). */}
      {pokazujRoznice && (
      <p className="mt-2 text-xs text-slate-600">
        {zamykaMiesiac ? (
          <>
            <span className="font-medium">Odczyt na koniec miesiąca</span> aplikacja
            porównuje z odczytem z końca poprzedniego miesiąca i kilometrami z GPS pomiędzy
            nimi. Różnicę rozkłada na przejazdy po terenie zakładu; bez odczytu z poprzedniego
            miesiąca albo przy zbyt dużej różnicy dokument zostaje bez zmian, a odczyt
            oznaczony do wyjaśnienia.
          </>
        ) : (
          <>
            <span className="font-medium">Odczyt kontrolny</span> niczego w dokumencie nie
            zmienia - tylko pokazuje, o ile GPS rozjeżdża się z licznikiem na ten moment.
          </>
        )}{' '}
        Godzina odczytu ogranicza porównanie do tras zakończonych przed odczytem.
      </p>
      )}

      {innyMiesiac && (
        <p className="mt-2 rounded-md bg-amber-50 px-3 py-2 text-sm text-amber-900 ring-1 ring-amber-300">
          <span className="font-medium">Uwaga: ta data jest spoza okresu tej ewidencji.</span>{' '}
          Korekta trafi do ewidencji za {nazwaMiesiaca(Number(data.slice(5, 7)))}{' '}
          {data.slice(0, 4)}, a nie do {nazwaMiesiaca(miesiac)} {rok} - a jeśli tamtej
          ewidencji jeszcze nie ma, odczyt poczeka na dane GPS i w tym miesiącu nic się nie
          zmieni. Zamykasz {nazwaMiesiaca(miesiac)}? Wpisz stan licznika{' '}
          <button
            type="button"
            className="underline"
            onClick={() => setData(domyslnaData(rok, miesiac))}
          >
            na {dataPL(ostatniDzienMiesiaca(rok, miesiac))}
          </button>.
        </p>
      )}

      {zdjecie && zdjecieWykonano && (
        <p className="mt-2 rounded-md bg-white px-3 py-2 text-sm text-slate-700 ring-1 ring-slate-300">
          Zdjęcie zrobiono <strong>{dataPL(dataISOPL(zdjecieWykonano))}</strong> o{' '}
          <strong>{godzinaPL(zdjecieWykonano)}</strong> - podstawiłem tę datę i godzinę
          powyżej. Jeśli licznik spisano kiedy indziej, popraw je ręcznie.
        </p>
      )}
      {zdjecie && zdjecieBezExif && (
        <p className="mt-2 rounded-md bg-amber-50 px-3 py-2 text-sm text-amber-900 ring-1 ring-amber-300">
          To zdjęcie nie ma zapisanej godziny wykonania - tak dzieje się ze zdjęciami
          przesłanymi komunikatorem albo zrzutami ekranu. Zdjęcie się zapisze, ale datę
          i godzinę odczytu wpisz samodzielnie. Najpewniejsze jest zdjęcie wgrane wprost
          z aparatu telefonu.
        </p>
      )}

      {moznaZamknac && (
        <p className="mt-2 rounded-md bg-white px-3 py-2 text-sm text-slate-700 ring-1 ring-slate-300">
          To ostatni dzień miesiąca. Zapisany teraz odczyt będzie <strong>kontrolny</strong>,
          czyli nie zmieni ewidencji. Jeśli zamykasz miesiąc,{' '}
          <button
            type="button"
            className="underline"
            onClick={() => setRodzaj('koniec_miesiaca')}
          >
            ustaw rodzaj „na koniec miesiąca”
          </button>.
        </p>
      )}

      {blad && (
        <p className="mt-2 rounded-md bg-red-50 px-3 py-2 text-sm text-red-700">{blad}</p>
      )}
      {komunikat && (
        <p className="mt-2 rounded-md bg-white px-3 py-2 text-sm text-slate-700 ring-1 ring-slate-200">
          {komunikat}
        </p>
      )}

      {odczyty.length > 0 && (
        <div className="mt-3">
          <button
            onClick={() => setRozwinieta((r) => !r)}
            className="text-xs font-medium text-blekit-ciemny hover:underline"
          >
            {rozwinieta
              ? 'Ukryj historię odczytów'
              : `Historia odczytów (${odczyty.length})`}
            {!rozwinieta && ostatni && (
              <span className="ml-1 font-normal text-slate-600">
                - ostatni {dataPL(ostatni.data_odczytu)}: {licznik(ostatni.stan)} km
                {ostatni.rodzaj === 'kontrolny' && ' (kontrolny)'}
              </span>
            )}
          </button>

          {rozwinieta && (
            <table className="mt-2 w-full text-left text-xs">
              <thead className="text-slate-500">
                <tr>
                  <th className="py-1 pr-3">Dzień odczytu</th>
                  <th className="py-1 pr-3">Godz.</th>
                  <th className="py-1 pr-3">Licznik</th>
                  <th className="py-1 pr-3">Zdjęcie</th>
                  {pokazujRoznice && <th className="py-1 pr-3">Z ewidencji</th>}
                  {pokazujRoznice && <th className="py-1 pr-3">Różnica</th>}
                  <th className="py-1 pr-3">{prosty ? 'Uwaga' : 'Wynik'}</th>
                  <th className="py-1 pr-3">Wpisał</th>
                  <th className="py-1" />
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-200">
                {odczyty.map((o) => (
                  <tr key={o.id}>
                    <td className="py-1 pr-3 whitespace-nowrap">{dataPL(o.data_odczytu)}</td>
                    <td className="py-1 pr-3 tabular-nums text-slate-600">
                      {o.godzina_odczytu ? o.godzina_odczytu.slice(0, 5) : 'cały dzień'}
                    </td>
                    <td className="py-1 pr-3 tabular-nums">{licznik(o.stan)}</td>
                    <td className="py-1 pr-3">
                      {o.zdjecie_sciezka ? (
                        <button
                          className="text-blekit-ciemny hover:underline"
                          onClick={() => void pokazZdjecie(o.zdjecie_sciezka!)}
                          title={o.zdjecie_wykonano
                            ? `Zrobione ${dataGodzinaPL(o.zdjecie_wykonano)}`
                            : 'Zdjęcie bez zapisanej godziny wykonania'}
                        >
                          pokaż
                        </button>
                      ) : <span className="text-slate-400">—</span>}
                    </td>
                    {pokazujRoznice && (
                      <td className="py-1 pr-3 tabular-nums text-slate-600">
                        {o.stan_wyliczony === null ? '—' : licznik(o.stan_wyliczony)}
                      </td>
                    )}
                    {pokazujRoznice && (
                      <td className="py-1 pr-3 tabular-nums">
                        {o.korekta_km === null
                          ? '—'
                          : `${o.korekta_km > 0 ? '+' : ''}${formatujKm(o.korekta_km)}`}
                      </td>
                    )}
                    <td className="py-1 pr-3">
                      {/* Stan przetwarzania odczytu to mechanika dokumentu - kierownik
                          widzi w tej kolumnie tylko własną uwagę. */}
                      {!prosty && (
                        <span className={cn(
                          'inline-flex rounded-full px-2 py-0.5 text-[11px] font-medium ring-1',
                          opisWyniku(o.wynik).klasa,
                        )}>
                          {opisWyniku(o.wynik).tekst}
                        </span>
                      )}
                      {o.uwaga && (
                        <span className={cn('text-slate-500', !prosty && 'ml-2')}>{o.uwaga}</span>
                      )}
                    </td>
                    <td className="py-1 pr-3 text-slate-600">{o.wpisal_nazwa || '—'}</td>
                    <td className="py-1 text-right">
                      {/* Rozkladanie roznicy dzieje sie samo przy zapisie odczytu
                          (patrz nalicz_odczyty_pojazdu w bazie). Ten przycisk to narzedzie
                          administratora na wypadek, gdy automat odmowil - np. gdy
                          urzadzenie nie zapisalo przejazdow i roznicy nie da sie rozlozyc
                          bez falszowania przebiegu. Ksiegowosc tego nie widzi i nie
                          rozlicza roznic. */}
                      {profil.administrator && o.korekta_km !== null
                        && Math.abs(Number(o.korekta_km)) >= 1 && (
                        <button
                          disabled={zajety}
                          onClick={() => void rozloz(o.id)}
                          className="mr-3 text-blekit-ciemny hover:underline disabled:opacity-50"
                          title="Rozkłada różnicę między licznikiem a GPS na trasy miesiąca
                                 i usuwa osobną pozycję korekcyjną z ewidencji"
                        >
                          rozłóż na trasy
                        </button>
                      )}
                      {ksiegowosc && (
                        <button
                          disabled={zajety}
                          onClick={() => void usun(o.id)}
                          className="text-slate-400 hover:text-red-700 hover:underline disabled:opacity-50"
                          title="Usuwa odczyt razem z jego pozycją korekcyjną i przelicza licznik"
                        >
                          usuń
                        </button>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </div>
      )}
    </div>
  )
}

/** Potwierdzenie pod tabelą tras: co kierownik wpisał jako stan licznika.
 *
 *  PO CO OSOBNO. Panel wpisywania jest na górze strony, a kierownik po uzupełnieniu
 *  kilkuset wierszy kończy pracę na dole - i nie ma stamtąd żadnego sygnału, że jego
 *  odczyt w ogóle się zapisał. Tu widzi własne wpisy: dzień, godzinę i liczbę
 *  z licznika.
 *
 *  CZEGO TU NIE MA. Różnicy między odczytem a ewidencją. Widzi ją wyłącznie
 *  administrator, w panelu na górze - patrz pokazujRoznice w OdczytyLicznika. */
export function PodsumowanieOdczytow({ vehicleId }: { vehicleId: string }) {
  const [odczyty, setOdczyty] = useState<OdczytLicznika[]>([])

  useEffect(() => {
    let aktualne = true
    void (async () => {
      const { data } = await supabase
        .from('odczyty_licznika')
        .select('id, data_odczytu, godzina_odczytu, stan, rodzaj, wpisal_nazwa')
        .eq('vehicle_id', vehicleId)
        .order('data_odczytu', { ascending: false })
        .limit(8)
      if (aktualne) setOdczyty((data ?? []) as OdczytLicznika[])
    })()
    return () => { aktualne = false }
  }, [vehicleId])

  if (odczyty.length === 0) return null

  return (
    <div className="rounded-lg border border-slate-200 bg-white p-4">
      <h3 className="text-sm font-semibold text-slate-800">Zapisane stany licznika</h3>
      <p className="mt-1 text-xs text-slate-500">
        Odczyty wpisane dla tego pojazdu.
      </p>
      <ul className="mt-2 divide-y divide-slate-100 text-sm">
        {odczyty.map((o) => (
          <li key={o.id} className="flex flex-wrap items-baseline gap-x-3 py-1.5">
            <span className="w-24 tabular-nums text-slate-700">{dataPL(o.data_odczytu)}</span>
            <span className="w-14 tabular-nums text-slate-500">
              {o.godzina_odczytu ? o.godzina_odczytu.slice(0, 5) : '—'}
            </span>
            <span className="tabular-nums font-medium text-slate-900">
              {licznik(o.stan)} km
            </span>
            <span className="text-xs text-slate-500">
              {o.rodzaj === 'kontrolny' ? 'odczyt kontrolny' : 'stan na koniec miesiąca'}
              {o.wpisal_nazwa ? ` · ${o.wpisal_nazwa}` : ''}
            </span>
          </li>
        ))}
      </ul>
    </div>
  )
}
