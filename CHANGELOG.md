# Changelog

## 1.10 – 2026-12-03
- `warnMinLevel` (Default 2): faultLevel 1, den der SF 2400 Pro jeden Abend ab der Dämmerung meldet, löst keine Warnung mehr aus; `is_error` warnt weiterhin immer

## 1.9 – 2026-12-02
- `set gridCharge <Watt> [Ziel-SoC] | off`: Laden aus dem Netz bis Ziel-SoC, mit Höchstdauer (`gridChargeSoc`, `gridChargeMaxH`), Reading `gridCharge`
- `acState` zeigt auch `test`, `gridcharge`, `fullcharge`, `heat`; Commandref (DE/EN) ergänzt

## 1.7 – 2026-12-01
- minSoc je nach Jahreszeit (`minSocWinterMonths`, `minSocWinter`, `minSocSummer`)
- `protectHyst`: Abstand für das Ende des Akkuschutzes einstellbar

## 1.5 – 2026-11-30
- Regelung rechnet vom zuletzt gesendeten Sollwert (`settleSec`, `followW`), kein Zickzack mehr bei großen Lastsprüngen
- Wartezeit nur nach großen Schritten, sofortige Reaktion bei Lastumkehr
- `gainFast` / `gainFastW` für große Lastsprünge, `gain` als Dämpfung

## 1.1 – 2026-11-30
- Winter-Volladen (`fullCharge*`), Reading `lastFull`

## 1.0 – 2026-11-30
- Wächter (`watchCalibH`, `watchHeatH`, `watchLowSocH`)
- Kalibrierung erkennen (`socStatus`), Reading `reason`
- AC-Heizen (`acHeat`), Akkuschutz mit PV-Laden (`protectCharge`)
- Telegram-taugliche Meldungen, Warnung/Fehler getrennt (`faultMinLevel`)

## 0.1 – 2026-10-27
- erste Version: Nulleinspeisung, Modi, Akkuschutz, AC-Überschussladen, kWh-Zähler
