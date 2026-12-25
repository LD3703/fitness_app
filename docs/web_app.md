# Webová verze aplikace (gymbar.app/app)

Celá aplikace GymBar v prohlížeči, s ikonou na ploše telefonu. Hodí se na
zkoušení na iPhonu **bez účtu Apple Developer, bez Macu a bez Sideloadly**
(tam instalace platí jen 7 dní, `docs/ios_sideload.md`).

## Přidání na plochu iPhonu

1. Otevři **https://gymbar.app/app** v **Safari**.
2. Klepni na **Sdílet** (čtvereček se šipkou) → **Přidat na plochu** →
   **Přidat**. (Když je tam přepínač „Otevřít jako webovou aplikaci“, nech
   ho zapnutý.)
3. Aplikaci dál otevírej **jen z ikony** na ploše. Safari a ikona mají každá
   vlastní data – průvodce nastavením proto vyplň až po otevření z ikony.

Android: Chrome → nabídka **⋮** → **Přidat na plochu / Nainstalovat**.

Odebrání ikony z plochy na iPhonu může smazat i data. Důležitá data si
předtím zálohuj (Profil → Zálohovat všechna data).

## Co umí a co ne

| Funguje | Nefunguje (v aplikaci je skryté) |
| --- | --- |
| Tréninky, plány, programy, cviky, odpočet pauzy | Upozornění (konec pauzy, pití, ranní připomínka) |
| Pití, váha, období, pokrok, rekordy, motivy | Kalendář telefonu, Apple Zdraví, hodinky, widgety |
| Záloha a obnovení, export CSV, sdílení karet | Přátelé, trenér, záloha do cloudu (Firebase) |
| Spuštění bez signálu | Statistiky používání a hlášení o pádech |

Odpočet pauzy počítá správně i po zamčení telefonu, jen na konec
neupozorní – musíš se podívat.

## Data

Data jsou jen v prohlížeči daného telefonu (SQLite přes OPFS), nikam se
neposílají. Do aplikace v telefonu (a zpět) je přeneseš souborem: **Profil →
Zálohovat všechna data** na jedné straně a **Obnovit ze zálohy** na druhé;
formát je stejný. Obnovení nahradí všechna data na cílové straně.

## Nasazení a aktualizace

Sestavuje se při nasazení webu: GitHub → **Actions → Nasazení Firebase →
Run workflow → `hosting`** (`docs/deploy.md`). Telefon si novou verzi stáhne
na pozadí při prvním spuštění po nasazení a použije ji **při dalším
spuštění** – aplikaci tedy zavři (vysuň z přepínače aplikací) a otevři znovu.
Verzi ukazuje Profil → O aplikaci.

Stránka má `noindex` (vyhledávače ji neukazují), ale otevře ji každý, kdo zná
adresu.

## Vývoj

```bash
dart run tool/build_web.dart                 # → docs/web/app (není v gitu)
npx firebase-tools@14 emulators:start --only hosting --project demo-gymbar
# → http://localhost:5000/app
```

`flutter run -d chrome` potřebuje předtím `dart run tool/build_web.dart
--assets-only` (připraví `web/sqlite3.wasm` a `web/drift_worker.js`).

- **`tool/build_web.dart`** – SQLite pro web z balíčku drift, build, doplnění
  seznamu souborů do service workeru.
- **`web/sw.js`** – provoz bez signálu; jedna verze = jedna cache.
- **`firebase.json`** – pro `/app` hlavičky `Cross-Origin-Opener-Policy`
  a `Cross-Origin-Embedder-Policy`. Bez nich drift použije pomalejší
  a méně spolehlivé IndexedDB. Stránka kvůli nim nemůže načítat cizí
  soubory bez CORS.
- **`lib/modules/data/backup_web.dart`** – záloha a obnovení bez disku.
- `index.html` povoluje jen vlastní skripty (CSP); plugin přihlášení přes
  Google by jinak načítal skript z accounts.google.com.
