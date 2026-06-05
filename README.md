# MODRIX Scale Tester

Samostatna mala Windows aplikace pro test seriovych vah bez spusteni celeho POSu.

## Spusteni pri ladeni

```powershell
powershell -ExecutionPolicy Bypass -File .\tool\run_windows.ps1
```

## Lokalni build

```powershell
powershell -ExecutionPolicy Bypass -File .\tool\build_windows.ps1
```

Vystup se pripravi do:

```text
build\dist\modrix_scale_tester_windows
```

Na pokladnu staci zkopirovat cely obsah teto slozky a spustit:

```text
modrix_scale_tester.exe
```

## Co aplikace testuje

- dostupne COM porty,
- protokol CAS ER+,
- timeout a odezvu vahy,
- raw odpoved v textu i HEX,
- prubezne mereni v nastavenem intervalu.

Kod cteni vahy je zkopirovany z POS `ScaleService`, aby se chovani dalo overit mimo velky POS build.
