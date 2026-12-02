# ZendureCtl – FHEM-Modul für Zendure SolarFlow 2400 Pro

Lokale Steuerung des **Zendure SolarFlow 2400 Pro** (getestet mit AB3000L) in FHEM – ohne HEMS, ohne Cloud-Abhängigkeit für die Regelung.
Nulleinspeisung über einen **Shelly Pro 3EM**, dazu Wintermodus, Akkuschutz, Heizen, Kalibrierung und Meldungen.

> *English summary below.*

## Funktionen

- **Nulleinspeisung** über den Shelly Pro 3EM, mit Dämpfung gegen Aufschwingen und schneller Reaktion auf große Lastsprünge
- **Modi:** Nulleinspeisung, Manuell (feste Watt), Laden_Fokus
- **Akkuschutz** an minSoc: PV direkt ins Haus oder PV in den Akku (`protectCharge`)
- **Akku voll:** PV wird durchgereicht, damit nicht abgeregelt wird
- **Winter-Volladen:** in den gewählten Monaten nachts per AC auf 100 %, wenn die letzten 100 % länger als X Tage her sind – verhindert Zwangskalibrierungen
- **minSoc je Jahreszeit:** automatisch z. B. 50 % im Winter, 10 % im Sommer
- **AC-Heizen:** meldet der Hub `heatState` = heating und es gibt keine PV, wird kurz auf AC Input Mode geschaltet
- **Netzladen von Hand:** `set Zendure_Regler gridCharge 800 80` lädt mit 800 W aus dem Netz bis 80 %, endet automatisch (Ziel-SoC, Höchstdauer `gridChargeMaxH`) oder mit `gridCharge off`; `acTest` prüft das AC-Laden 2 Minuten lang
- **Kalibrierung** (`socStatus`) wird erkannt, das Modul hält sich dann raus
- **Wächter:** Meldung, wenn Kalibrierung, Heizen oder niedriger SoC zu lange dauern
- **Meldungen** per Telegram o. Ä. (Fehler/Warnungen, Heizen, Modus, Akku voll/Schutz)
- **kWh-Zähler** (PV, Laden, Entladen, Abgabe, AC-Eingang) für DbLog/Grafana
- **Testlauf:** `control off` rechnet nur, sendet nichts

## Voraussetzungen

- FHEM mit `MQTT2_SERVER`, der Zendure als `MQTT2_DEVICE` (lokales MQTT in der Zendure-App eingerichtet)
- `setList` im Zendure-Device für mindestens `outputLimit`, `inputLimit`, `acMode`, `smartMode`, `minSoc` (Beispiel unten)
- Shelly Pro 3EM in FHEM mit Reading `total_act_power` (+ Bezug / − Einspeisung)
- **HEMS in der Zendure-App aus**
- optional: IP des Zendure für die zenSDK-HTTP-Abfrage (`httpHost`) – Fehlerstatus, Temperaturen, Heizen, Kalibrierung

## Installation

### Per FHEM-Update (empfohlen)

```
update add https://raw.githubusercontent.com/hh-pirat/fhem-zendurectl/main/controls_zendurectl.txt
update all https://raw.githubusercontent.com/hh-pirat/fhem-zendurectl/main/controls_zendurectl.txt
shutdown restart
```

### Manuell

`FHEM/98_ZendureCtl.pm` nach `/opt/fhem/FHEM/` kopieren, dann in FHEM:

```
reload 98_ZendureCtl
```

## Einrichtung

```
define Zendure_Regler ZendureCtl <Zendure-MQTT2-Device> <Shelly-Device>
attr Zendure_Regler httpHost <IP des Zendure>
attr Zendure_Regler initCmds smartMode ON
attr Zendure_Regler notifyCmd set <TelegramBot> msg $MSG
```

Erst im **Testlauf** (`control off`, Standard) prüfen, ob `state` plausibel ist, dann:

```
set Zendure_Regler control on
```

Alle Attribute stehen in der Commandref: `help ZendureCtl` (Deutsch und Englisch).

### Beispiel-`setList` für das Zendure-MQTT2_DEVICE

`<SN>` durch die Seriennummer des Hubs ersetzen:

```
outputLimit:slider,0,10,2400 Zendure/number/<SN>/outputLimit/set $EVTPART1
inputLimit:slider,0,10,2400 Zendure/number/<SN>/inputLimit/set $EVTPART1
socSet:slider,70,1,100 Zendure/number/<SN>/socSet/set $EVTPART1
minSoc:slider,5,1,50 Zendure/number/<SN>/minSoc/set $EVTPART1
smartMode:ON,OFF Zendure/switch/<SN>/smartMode/set $EVTPART1
acMode:Input_mode,Output_mode { my $v=$EVTPART1; $v=~s/_/ /g; "Zendure/select/<SN>/acMode/set $v" }
```

## Regelung einstellen

Der Zendure meldet seine Abgabe per MQTT nur alle 10–20 s und braucht ein paar Sekunden zum Umfahren. Das Modul rechnet deshalb vom zuletzt gesendeten Sollwert aus und dämpft kleine Abweichungen.

| Attribut | Standard | Bedeutung |
|---|---|---|
| `interval` | 5 | Sekunden zwischen zwei Regelzyklen (3 hat sich bewährt) |
| `targetGridW` | 10 | Zielwert am Zähler: + Bezug, 0 = genau null, − Einspeisung |
| `gain` | 0.5 | Anteil der Abweichung, der pro Zyklus korrigiert wird |
| `gainFast` | 0.9 | Korrekturanteil bei großen Lastsprüngen |
| `gainFastW` | 100 | ab dieser Abweichung (W) gilt `gainFast` |
| `hystW` | 10 | neues Limit erst ab dieser Änderung (W) senden |
| `settleSec` | 6 | nach großem Schritt warten, bis der Zendure nachgezogen hat |
| `followW` | 80 | liefert der Zendure danach weniger als vorgegeben, wird mit der echten Abgabe gerechnet |
| `maxOutW` | 2400 | Obergrenze Output-Limit (zusätzlich `inverseMaxPower`) |

Bewährte Werte: `interval 3`, `gain 0.4`, `hystW 10`, `targetGridW 5`.

**Tipps:** schwingt → `gain` kleiner · bleibt lange neben dem Ziel → `gain` größer / `hystW` kleiner · zu lange Einspeisung nach großen Verbrauchern → `gainFastW` kleiner · überschießt → `gainFast` kleiner.
Zum Bewerten **`total_act_power`** (Summe aller Phasen) nutzen, nicht die Energiezähler pro Phase.

## Winterbetrieb

```
attr Zendure_Regler fullChargeMonths 11,12,1,2
attr Zendure_Regler fullChargeDays 14
attr Zendure_Regler fullChargeHour 1
attr Zendure_Regler fullChargeW 800
attr Zendure_Regler minSocWinterMonths 11,12,1,2
attr Zendure_Regler minSocWinter 50
attr Zendure_Regler minSocSummer 10
```

Hinweis: Die automatische SoC-Kalibrierung des Geräts lädt ohne HEMS bei mir **nicht** über AC. Das Winter-Volladen sorgt dafür, dass der Akku regelmäßig 100 % erreicht und die Zwangskalibrierung gar nicht erst nötig wird.

## Haftung

Nutzung auf eigene Gefahr. Getestet nur mit SF 2400 Pro + 1× AB3000L (BMS 1.1.3), Shelly Pro 3EM, lokales MQTT.
Die Schutzfunktionen des Geräts (BMS, Kälteschutz) bleiben unabhängig von diesem Modul aktiv.

---

## English summary

FHEM module for local control of the **Zendure SolarFlow 2400 Pro** (no HEMS): zero feed-in based on a Shelly Pro 3EM with damping and fast response to load steps, manual and charge-focus modes, battery protection, winter full-charge scheduling, seasonal minSoc, AC heating when the hub reports heating without PV, calibration detection, watchdogs, notifications and kWh counters. Manual grid charging with `set <name> gridCharge <W> [SoC]` (ends automatically at the target SoC or after `gridChargeMaxH`).
Install via `update add …/controls_zendurectl.txt` or copy `FHEM/98_ZendureCtl.pm`. Full attribute reference: `help ZendureCtl`.

## Lizenz

GPL-2.0 (wie FHEM)
