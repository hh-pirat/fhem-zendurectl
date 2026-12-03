##############################################
# $Id: 98_ZendureCtl.pm 1.10 2026-12-03 $
#
# FHEM-Modul: Regelung fuer Zendure SolarFlow 2400 Pro (lokales MQTT)
#
# define <name> ZendureCtl <MQTT2_DEVICE-Zendure> <Shelly-Device>
#
# Das Modul liest Werte aus dem MQTT2_DEVICE und dem Shelly,
# rechnet im Timer und sendet Befehle per "set <MQTT2_DEVICE> ...".
# Das MQTT2_DEVICE braucht dafuer setList-Eintraege (outputLimit, ...).
##############################################
package main;

use strict;
use warnings;
use HttpUtils;
use JSON::PP ();

# Standard-Readingnamen (zenSDK-Doku). Per Attribut rdXxx ueberschreibbar,
# falls die lokalen MQTT-Namen abweichen.
my %ZendureCtl_RD = (
  Out       => 'outputHomePower',   # Abgabe ans Haus (W)
  Pv        => 'solarInputPower',   # PV gesamt (W)
  Soc       => 'electricLevel',     # SoC (%)
  SocSet    => 'socSet',            # Ziel-SoC (%)
  OutLimit  => 'outputLimit',       # aktuell gesetztes Output-Limit (W)
  InLimit   => 'inputLimit',        # aktuell gesetztes Input-Limit (W)
  AcIn      => 'gridInputPower',    # AC-Eingang (W)
  AcMode    => 'acMode',            # Text: "Input mode" / "Output mode"
  Charge    => 'outputPackPower',   # Akku-Ladeleistung (W)
  Discharge => 'packInputPower',    # Akku-Entladeleistung (W)
  Fault     => 'faultLevel',        # Fehlerstufe
  InvMax    => 'inverseMaxPower',   # max. Wechselrichterleistung laut Geraet (W)
  MinSoc    => 'minSoc',            # Min-SoC im Geraet (%)
  Pv1       => 'solarPower1',       # PV-Eingang 1..4 (W)
  Pv2       => 'solarPower2',
  Pv3       => 'solarPower3',
  Pv4       => 'solarPower4',
  Avail     => 'availability',      # online/offline (LWT)
  SocStatus => 'socStatus',         # Text: idle / calibrating
  Meter     => 'total_act_power',   # Reading am Shelly (+Bezug / -Einspeisung)
);

sub ZendureCtl_Initialize {
  my ($hash) = @_;
  $hash->{DefFn}   = "ZendureCtl_Define";
  $hash->{UndefFn} = "ZendureCtl_Undef";
  $hash->{SetFn}   = "ZendureCtl_Set";
  $hash->{AttrFn}  = "ZendureCtl_Attr";
  $hash->{AttrList} =
      "disable:0,1 interval targetGridW gain gainFast gainFastW settleSec followW valueStaleSec hystW maxOutW maxInW maxInterval "
    . "reserveSoc socFullOn socFullOff meterStaleSec offlineSec staleSafeW protectCharge:0,1 protectHyst acResendSec minSocWinterMonths minSocWinter minSocSummer cmdMinSoc calibPause:0,1 calibTopSoc calibIdleW calibIdleSec watchCalibH watchHeatH watchLowSocH fullChargeMonths fullChargeDays fullChargeHour fullChargeW fullChargeMaxH acHeat:0,1 acHeatW acHeatPvW calibAcW "
    . "acStartW acStopW acDelay acBufferW acModeCharge acModeDischarge gridChargeSoc gridChargeMaxH "
    . "cmdOut cmdIn cmdAcMode initCmds httpHost httpInterval faultMinLevel warnMinLevel notifyCmd notifyLimitInterval "
    . "notifyEvents:multiple-strict,alarm,mode,control,ac,protect,full,heat,limit "
    . join(" ", map { "rd$_" } sort keys %ZendureCtl_RD) . " "
    . $readingFnAttributes;
}

sub ZendureCtl_Define {
  my ($hash, $def) = @_;
  my @a = split("[ \t]+", $def);
  return "Usage: define <name> ZendureCtl <MQTT2_DEVICE-Zendure> <Shelly-Device>"
    if @a != 4;
  my $name = $a[0];
  $hash->{ZDEV} = $a[2];
  $hash->{MDEV} = $a[3];
  if ($init_done) {
    return "Device $a[2] existiert nicht" if !$defs{$a[2]};
    return "Device $a[3] existiert nicht" if !$defs{$a[3]};
  }
  $hash->{helper} = { start => time, alarm => {}, sent => {}, sentT => {}, notifyT => {},
                      ac => { state => 'idle' } };
  readingsSingleUpdate($hash, 'mode',    'Nulleinspeisung', 0)
    if !defined ReadingsVal($name, 'mode', undef);
  readingsSingleUpdate($hash, 'control', 'off', 0)
    if !defined ReadingsVal($name, 'control', undef);
  readingsSingleUpdate($hash, 'acCharge', 'off', 0)
    if !defined ReadingsVal($name, 'acCharge', undef);
  readingsSingleUpdate($hash, 'manualW', 0, 0)
    if !defined ReadingsVal($name, 'manualW', undef);
  readingsSingleUpdate($hash, 'state', 'initialized', 0);
  RemoveInternalTimer($hash, "ZendureCtl_Tick");
  InternalTimer(gettimeofday() + 10, "ZendureCtl_Tick", $hash);
  return undef;
}

sub ZendureCtl_Undef {
  my ($hash, $name) = @_;
  RemoveInternalTimer($hash, "ZendureCtl_Tick");
  RemoveInternalTimer($hash, "ZendureCtl_HttpTick");
  return undef;
}

sub ZendureCtl_Attr {
  my ($cmd, $name, $attrName, $val) = @_;
  if ($cmd eq 'set' && $attrName =~
      /^(interval|targetGridW|gain|gainFast|gainFastW|settleSec|followW|valueStaleSec|hystW|maxOutW|maxInW|maxInterval|reserveSoc|socFullOn|socFullOff|meterStaleSec|offlineSec|staleSafeW|acStartW|acStopW|acDelay|acBufferW|notifyLimitInterval|httpInterval|faultMinLevel|warnMinLevel|acHeatW|acHeatPvW|calibAcW|calibTopSoc|calibIdleW|calibIdleSec|protectHyst|acResendSec|minSocWinter|minSocSummer|watchCalibH|watchHeatH|watchLowSocH|fullChargeDays|fullChargeHour|fullChargeW|fullChargeMaxH|gridChargeSoc|gridChargeMaxH)$/) {
    return "$attrName: Wert muss eine Zahl sein" if $val !~ /^-?\d+(\.\d+)?$/;
  }
  if ($cmd eq 'set' && $attrName eq 'minSocWinterMonths') {
    return "minSocWinterMonths: Monate 1-12 mit Komma getrennt, z.B. 11,12,1,2 (leer = aus)"
      if $val ne '' && $val !~ /^\s*(1[0-2]|[1-9])(\s*,\s*(1[0-2]|[1-9]))*\s*$/;
  }
  if ($cmd eq 'set' && $attrName eq 'fullChargeMonths') {
    return "fullChargeMonths: Monate 1-12 mit Komma getrennt, z.B. 11,12,1,2 (leer = aus)"
      if $val ne '' && $val !~ /^\s*(1[0-2]|[1-9])(\s*,\s*(1[0-2]|[1-9]))*\s*$/;
  }
  return undef;
}

sub ZendureCtl_Kick {
  my ($hash) = @_;
  RemoveInternalTimer($hash, "ZendureCtl_Tick");
  InternalTimer(gettimeofday() + 1, "ZendureCtl_Tick", $hash);
}

sub ZendureCtl_Set {
  my ($hash, $name, $cmd, @a) = @_;
  my $maxOut = AttrVal($name, 'maxOutW', 2400);
  my $list = "mode:Manuell,Nulleinspeisung,Laden_Fokus manualW:slider,0,10,$maxOut "
           . "acCharge:on,off control:on,off run:noArg "
           . "gridReverse:0,1,2 gridOffMode:Normal,Sparmodus,Aus acTest:slider,100,50,1000 gridCharge";
  return "Unknown argument ?, choose one of $list" if !defined $cmd;
  my $v = $a[0];

  if ($cmd eq 'mode') {
    return "mode: Manuell, Nulleinspeisung oder Laden_Fokus"
      if !defined $v || $v !~ /^(Manuell|Nulleinspeisung|Laden_Fokus)$/;
    my $old = ReadingsVal($name, 'mode', '?');
    readingsSingleUpdate($hash, 'mode', $v, 1);
    ZendureCtl_Notify($hash, 'mode', "Modus: $old -> $v") if $old ne $v;
    ZendureCtl_Kick($hash);
  }
  elsif ($cmd eq 'manualW') {
    return "manualW: Zahl erwartet" if !defined $v || $v !~ /^\d+(\.\d+)?$/;
    $v = $maxOut if $v > $maxOut;
    my $old = ReadingsVal($name, 'manualW', 0);
    readingsSingleUpdate($hash, 'manualW', int($v), 1);
    ZendureCtl_Notify($hash, 'mode', "Manuelle Vorgabe: $old W -> " . int($v) . " W") if $old != int($v);
    ZendureCtl_Kick($hash);
  }
  elsif ($cmd eq 'acCharge') {
    return "acCharge: on oder off" if !defined $v || $v !~ /^(on|off)$/;
    my $old = ReadingsVal($name, 'acCharge', 'off');
    readingsSingleUpdate($hash, 'acCharge', $v, 1);
    ZendureCtl_Notify($hash, 'ac', "AC-Ueberschussladen: $old -> $v") if $old ne $v;
    ZendureCtl_Kick($hash);
  }
  elsif ($cmd eq 'control') {
    return "control: on oder off" if !defined $v || $v !~ /^(on|off)$/;
    $hash->{helper}{initDone} = 0;
    $hash->{helper}{sent} = {};
    $hash->{helper}{sentT} = {};
    my $old = ReadingsVal($name, 'control', 'off');
    if ($v eq 'off' && $hash->{helper}{gc}) {
      # ohne Regelung kein Netzladen: beenden, damit es nicht spaeter ueberraschend weiterlaeuft
      delete $hash->{helper}{gc};
      readingsSingleUpdate($hash, 'gridCharge', 'off', 1);
      ZendureCtl_Notify($hash, 'ac', "Netzladen beendet: Regelung wurde ausgeschaltet");
    }
    readingsSingleUpdate($hash, 'control', $v, 1);
    ZendureCtl_Notify($hash, 'control', "Regelung: $old -> $v "
      . ($v eq 'on' ? "(Befehle werden an den Zendure gesendet)" : "(Testlauf, es wird nichts gesendet)"))
      if $old ne $v;
    ZendureCtl_Kick($hash);
  }
  elsif ($cmd eq 'acTest') {
    $v = 300 if !defined $v || $v eq '';
    return "acTest: Watt (100-2400) erwartet" if $v !~ /^\d+$/ || $v < 50 || $v > 2400;
    return "acTest: nur mit control on moeglich" if ReadingsVal($name, 'control', 'off') ne 'on';
    $hash->{helper}{acTest} = { until => time + 120, w => int($v), max => 0 };
    ZendureCtl_Notify($hash, 'mode', "AC-Test gestartet: 2 Minuten Laden aus dem Netz mit $v W");
    ZendureCtl_Kick($hash);
  }
  elsif ($cmd eq 'gridCharge') {
    return "gridCharge: <Watt> [Ziel-SoC] oder off" if !defined $v || $v eq '';
    if ($v eq 'off') {
      if ($hash->{helper}{gc}) {
        delete $hash->{helper}{gc};
        ZendureCtl_Notify($hash, 'ac', "Netzladen beendet: manuell ausgeschaltet");
      }
      readingsSingleUpdate($hash, 'gridCharge', 'off', 1);
      ZendureCtl_Kick($hash);
      return undef;
    }
    return "gridCharge: Watt (50-2400) oder off erwartet" if $v !~ /^\d+$/ || $v < 50 || $v > 2400;
    my $soc = $a[1];
    return "gridCharge: Ziel-SoC 1-100 erwartet" if defined $soc && ($soc !~ /^\d+$/ || $soc < 1 || $soc > 100);
    return "gridCharge: nur mit control on moeglich" if ReadingsVal($name, 'control', 'off') ne 'on';
    my $maxIn = AttrVal($name, 'maxInW', 2400);
    $v = $maxIn if $v > $maxIn;
    $soc //= AttrVal($name, 'gridChargeSoc', 100);
    my $maxH = AttrVal($name, 'gridChargeMaxH', 8);
    $hash->{helper}{gc} = { w => int($v), soc => int($soc), start => time, seen => 0 };
    readingsSingleUpdate($hash, 'gridCharge', int($v), 1);
    ZendureCtl_Notify($hash, 'ac', sprintf("Netzladen gestartet: %d W bis SoC %d %%%s", $v, $soc,
      $maxH > 0 ? ", hoechstens $maxH Stunden" : ""));
    ZendureCtl_Kick($hash);
  }
  elsif ($cmd eq 'run') {
    $hash->{helper}{httpLast} = 0;
    ZendureCtl_Kick($hash);
  }
  elsif ($cmd eq 'gridReverse') {
    return "gridReverse: 0, 1 oder 2" if !defined $v || $v !~ /^[0-2]$/;
    my $e = ZendureCtl_HttpWrite($hash, 'gridReverse', $v);
    return $e if $e;
    ZendureCtl_Notify($hash, 'mode', "Einstellung gridReverse: "
      . ReadingsVal($name, 'dev_gridReverse', '?') . " -> $v");
  }
  elsif ($cmd eq 'gridOffMode') {
    my %m = (Normal => 0, Sparmodus => 1, Aus => 2);
    return "gridOffMode: Normal, Sparmodus oder Aus" if !defined $v || !exists $m{$v};
    my $e = ZendureCtl_HttpWrite($hash, 'gridOffMode', $m{$v});
    return $e if $e;
    ZendureCtl_Notify($hash, 'mode', "Einstellung gridOffMode: "
      . ReadingsVal($name, 'dev_gridOffMode', '?') . " -> $m{$v} ($v)");
  }
  else {
    return "Unknown argument $cmd, choose one of $list";
  }
  return undef;
}

sub ZendureCtl_Tick {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  RemoveInternalTimer($hash, "ZendureCtl_Tick");
  my $iv = AttrVal($name, 'interval', 5);
  $iv = 2 if $iv < 2;
  InternalTimer(gettimeofday() + $iv, "ZendureCtl_Tick", $hash);
  return if IsDisabled($name);
  my $hhost = AttrVal($name, 'httpHost', '');
  if ($hhost ne '') {
    my $hi = AttrVal($name, 'httpInterval', 60);
    $hi = 10 if $hi < 10;
    ZendureCtl_HttpPoll($hash)
      if time - ($hash->{helper}{httpLast} // 0) >= $hi;
  }
  eval { ZendureCtl_Run($hash); 1 } or do {
    Log3 $name, 1, "$name: Fehler in Regelung: $@";
  };
  return;
}

# ---------- Hilfsfunktionen ----------

sub ZendureCtl_Num {
  my ($dev, $rd) = @_;
  my $v = ReadingsVal($dev, $rd, undef);
  return undef if !defined $v;
  return ($v =~ /^\s*(-?\d+(?:\.\d+)?)/) ? $1 + 0 : undef;
}

# Alter der juengsten Nachricht irgendeines Readings im Device
sub ZendureCtl_DevAge {
  my ($dev) = @_;
  return 99999 if !$defs{$dev} || !$defs{$dev}{READINGS};
  my $newest = 0;
  foreach my $r (values %{ $defs{$dev}{READINGS} }) {
    next if !$r->{TIME};
    my $t = time_str2num($r->{TIME});
    $newest = $t if $t > $newest;
  }
  return $newest ? time - $newest : 99999;
}

# Vergleich fuer Text-Werte: Gross/Klein und _ vs. Leerzeichen egal
sub ZendureCtl_Norm {
  my ($v) = @_;
  $v = lc($v // '');
  $v =~ s/_/ /g;
  return $v;
}

sub ZendureCtl_Clamp {
  my ($v, $lo, $hi) = @_;
  $v = $lo if $v < $lo;
  $v = $hi if $v > $hi;
  return $v;
}

# Zentrale Meldefunktion: Log, Reading lastEvent und optional notifyCmd
sub ZendureCtl_Notify {
  my ($hash, $type, $msg) = @_;
  my $name = $hash->{NAME};
  my %on = map { $_ => 1 }
           split(/\s*,\s*/, AttrVal($name, 'notifyEvents', 'alarm,mode,control,ac,protect,full,heat'));
  return if !$on{$type};
  Log3 $name, 3, "$name: [$type] $msg";
  readingsSingleUpdate($hash, 'lastEvent', "$type: $msg", 1);
  my $cmd = AttrVal($name, 'notifyCmd', '');
  return if $cmd eq '';
  my $t = "$name: $msg";
  $t =~ s/[;"'\$\\]//g;
  $t =~ s/[_*`\[\]]/ /g;      # Markdown-Zeichen entfernen (Telegram lehnt sonst ab)
  $cmd =~ s/\$MSG/$t/g;
  my $r = fhem($cmd);
  Log3 $name, 2, "$name: notifyCmd Fehler: $r" if $r;
}

sub ZendureCtl_Alarm {
  my ($hash, $key, $bad, $msg) = @_;
  my $h = $hash->{helper};
  return if (time - $h->{start}) < 90;       # Schonfrist nach Start
  my $now = $bad ? 1 : 0;
  my $was = $h->{alarm}{$key} // ReadingsNum($hash->{NAME}, "alarm_$key", 0);
  return if $was == $now;
  $h->{alarm}{$key} = $now;
  readingsSingleUpdate($hash, "alarm_$key", $now, 1);
  ZendureCtl_Notify($hash, 'alarm',
    $now ? ($key eq 'warn' ? "WARNUNG: $msg" : "ALARM: $msg")
         : ($key eq 'warn' ? "Warnung beendet" : "Alarm beendet: $key wieder in Ordnung"));
}

# Sendet "set <zdev> <cmd> <val>" nur bei Bedarf (Hysterese/Intervall).
# Rueckgabe: 1 wenn gesendet (oder im Testlauf gesendet wuerde)
sub ZendureCtl_Push {
  my ($hash, $key, $cmd, $val, $hyst, $maxAge, $cur) = @_;
  my $name = $hash->{NAME};
  my $h = $hash->{helper};
  my $now = time;
  my $last  = $h->{sent}{$key};
  my $lastT = $h->{sentT}{$key} // 0;
  my $ref = defined $cur ? $cur : $last;
  my $need;
  if ($val =~ /^-?\d+(?:\.\d+)?$/) {
    $need = !defined $ref
         || abs($val - $ref) > $hyst
         || ($val == 0 && $ref != 0)
         || ($now - $lastT) >= $maxAge;
  } else {
    $need = !defined $ref
         || ZendureCtl_Norm($val) ne ZendureCtl_Norm($ref)
         || ($now - $lastT) >= $maxAge;
  }
  return 0 if !$need;
  return 1 if ReadingsVal($name, 'control', 'off') ne 'on';   # Testlauf
  my $r = fhem("set $hash->{ZDEV} $cmd $val");
  if ($r) {
    Log3 $name, 2, "$name: set $hash->{ZDEV} $cmd $val -> $r";
    return 0;
  }
  $h->{lastStep} = $val - (defined $last ? $last : (defined $cur ? $cur : $val)) if $key eq 'out';
  $h->{sent}{$key}  = $val;
  $h->{sentT}{$key} = $now;
  if (($key eq 'out' || $key eq 'in') && (!defined $ref || $ref != $val)) {
    my $li = AttrVal($name, 'notifyLimitInterval', 300);
    if (($now - ($h->{notifyT}{$key} // 0)) >= $li) {
      $h->{notifyT}{$key} = $now;
      ZendureCtl_Notify($hash, 'limit', sprintf("%s: %s -> %d W",
        $key eq 'out' ? 'Output-Limit' : 'Input-Limit',
        defined $ref ? $ref : '?', $val));
    }
  }
  return 1;
}

sub ZendureCtl_State {
  my ($hash, $txt) = @_;
  readingsSingleUpdate($hash, 'state', $txt, 1);
  return;
}

# AC-Richtung setzen. Mit httpHost: Ein- und Ausstieg als EIN gemeinsamer
# HTTP-Befehl (smartMode, acMode, outputLimit, inputLimit). Einzelne Befehle
# nimmt der Zendure fuer einen Moduswechsel nicht an. Innerhalb des
# Input-Modus wird nur noch inputLimit nachgefuehrt.
# Ohne httpHost: wie frueher einzeln per MQTT.
# $wantIn: 1 = aus dem Netz laden mit $inW, 0 = normale Abgabe mit $outW
sub ZendureCtl_AcSet {
  my ($hash, $wantIn, $inW, $outW, $rdh, $hyst, $maxInt) = @_;
  my $name = $hash->{NAME};
  my $z    = $hash->{ZDEV};
  my $h    = $hash->{helper};
  my $now  = time;
  my $A = sub { AttrVal($name, $_[0], $_[1]) };
  my $curMode = ReadingsVal($z, $rdh->{AcMode}, '');
  my $isIn = (ZendureCtl_Norm($curMode) =~ /input/ || $curMode eq '1') ? 1 : 0;
  my $acIn = ZendureCtl_Num($z, $rdh->{AcIn}) // 0;
  my $control = ReadingsVal($name, 'control', 'off') eq 'on';
  my $http = $A->('httpHost', '') ne '' && $h->{sn};

  if ($http) {
    my $resend = ($now - ($h->{acSetT} // 0)) >= $A->('acResendSec', 60);
    # hoechstens 3 Versuche pro Richtung, damit smartMode (Flash) nicht dauernd geschrieben wird
    my $dir = $wantIn ? 'in' : 'out';
    if (($h->{acTryDir} // '') ne $dir) { $h->{acTryDir} = $dir; $h->{acTries} = 0; }
    $resend = 0 if ($h->{acTries} // 0) >= 3;
    if ($wantIn) {
      # Einstieg: nicht im Input-Modus, oder im Modus aber es kommt nichts (Befehl nicht angekommen)
      if (!$isIn || ($acIn <= 20 && $resend && ($h->{acSetMode} // '') eq 'in')) {
        return 0 if (($h->{acSetMode} // '') eq 'in' || ($h->{acTries} // 0) >= 3) && !$resend;
        return 1 if !$control;
        my $e = ZendureCtl_HttpWriteMulti($hash,
          { smartMode => 1, acMode => 1, outputLimit => 0, inputLimit => int($inW) });
        if ($e) { Log3 $name, 2, "$name: AC-Einstieg nicht gesendet: $e"; return 0; }
        Log3 $name, 3, "$name: AC-Einstieg (HTTP): inputLimit ".int($inW);
        $h->{acSetT} = $now; $h->{acSetMode} = 'in'; $h->{acTries}++;
        ZendureCtl_Notify($hash, 'ac', "Zendure reagiert nicht auf AC-Laden (3 Versuche) - acMode/inputLimit pruefen")
          if $h->{acTries} == 3;
        $h->{sent}{in} = int($inW); $h->{sentT}{in} = $now;
        $h->{sent}{out} = 0; $h->{sentT}{out} = $now;
        return 1;
      }
      $h->{acSetMode} = 'in';
      return ZendureCtl_Push($hash, 'in', $A->('cmdIn', 'inputLimit'), int($inW), $hyst, $maxInt,
                             ZendureCtl_Num($z, $rdh->{InLimit}));
    }
    # Ausstieg: im Input-Modus oder es wird noch aus dem Netz geladen
    if ($isIn || $acIn > 20) {
      return 0 if (($h->{acSetMode} // '') eq 'out' || ($h->{acTries} // 0) >= 3) && !$resend;
      return 1 if !$control;
      my $e = ZendureCtl_HttpWriteMulti($hash,
        { smartMode => 1, acMode => 2, outputLimit => int($outW), inputLimit => 0 });
      if ($e) { Log3 $name, 2, "$name: AC-Ausstieg nicht gesendet: $e"; return 0; }
      Log3 $name, 3, "$name: AC-Ausstieg (HTTP): outputLimit ".int($outW);
      $h->{acSetT} = $now; $h->{acSetMode} = 'out'; $h->{acTries}++;
      $h->{sent}{in} = 0; $h->{sentT}{in} = $now;
      $h->{sent}{out} = int($outW); $h->{sentT}{out} = $now;
      return 1;
    }
    $h->{acSetMode} = 'out';
    return 0;
  }

  # Fallback ohne httpHost: einzeln per MQTT
  my $want = $wantIn ? $A->('acModeCharge', 'Input_mode') : $A->('acModeDischarge', 'Output_mode');
  my $n = 0;
  $n += ZendureCtl_Push($hash, 'acMode', $A->('cmdAcMode', 'acMode'), $want, 0, 15, $curMode)
    if ZendureCtl_Norm($curMode) ne ZendureCtl_Norm($want);
  $n += ZendureCtl_Push($hash, 'in', $A->('cmdIn', 'inputLimit'), $wantIn ? int($inW) : 0,
                        $wantIn ? $hyst : 0, $maxInt, ZendureCtl_Num($z, $rdh->{InLimit}));
  return $n;
}

# ---------- HTTP-Schnittstelle des Zendure (zusaetzliche Werte, Einstellungen) ----------

# Einmaliger HTTP-Abruf (wird vom Haupt-Tick nach httpInterval aufgerufen)
sub ZendureCtl_HttpPoll {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my $host = AttrVal($name, 'httpHost', '');
  return if $host eq '';
  $hash->{helper}{httpLast} = time;
  HttpUtils_NonblockingGet({
    url      => "http://$host/properties/report",
    timeout  => 8,
    hash     => $hash,
    callback => \&ZendureCtl_HttpReport,
  });
}

sub ZendureCtl_HttpTick {
  my ($hash) = @_;
  ZendureCtl_HttpPoll($hash);
}

sub ZendureCtl_HttpReport {
  my ($param, $err, $data) = @_;
  my $hash = $param->{hash};
  my $name = $hash->{NAME};
  if ($err || !$data) {
    readingsSingleUpdate($hash, 'httpState', 'Fehler: ' . ($err || 'keine Antwort'), 1);
    return;
  }
  my $d = eval { JSON::PP::decode_json($data) };
  if (!$d || ref($d->{properties}) ne 'HASH') {
    readingsSingleUpdate($hash, 'httpState', 'Antwort nicht lesbar', 1);
    return;
  }
  my $p = $d->{properties};
  $hash->{helper}{sn} = $d->{sn} if $d->{sn};
  my %map = (
    dev_faultLevel => 'faultLevel', dev_isError => 'is_error', dev_rssi => 'rssi',
    dev_gridState => 'gridState', dev_acStatus => 'acStatus', dev_dcStatus => 'dcStatus',
    dev_pvStatus => 'pvStatus', dev_socLimit => 'socLimit', dev_fanMode => 'Fanmode',
    dev_fanSpeed => 'Fanspeed', dev_chargeMaxLimit => 'chargeMaxLimit',
    dev_gridStandard => 'gridStandard', dev_batCalTime => 'batCalTime',
    dev_gridReverse => 'gridReverse', dev_gridOffMode => 'gridOffMode',
    dev_offGridState => 'offGridState', dev_acCouplingState => 'acCouplingState',
    dev_dryNodeState => 'dryNodeState', dev_phaseSwitch => 'phaseSwitch',
    dev_heatState => 'heatState', dev_packState => 'packState', dev_packNum => 'packNum',
    dev_bypass => 'pass', dev_acMode => 'acMode',
  );
  readingsBeginUpdate($hash);
  foreach my $r (sort keys %map) {
    my $v = $p->{ $map{$r} };
    readingsBulkUpdate($hash, $r, $v) if defined $v;
  }
  readingsBulkUpdate($hash, 'dev_batVoltV', sprintf("%.2f", $p->{BatVolt} / 100))
    if defined $p->{BatVolt};
  readingsBulkUpdate($hash, 'dev_hubTempC', sprintf("%.1f", ($p->{hyperTmp} - 2731.5) / 10))
    if defined $p->{hyperTmp} && $p->{hyperTmp} =~ /^-?\d+(?:\.\d+)?$/;
  # Akku-Packs: Temperatur (0,1 K) und SoC, falls im Report vorhanden
  my $tMin;
  if (ref($d->{packData}) eq 'ARRAY') {
    my $i = 0;
    foreach my $pk (@{ $d->{packData} }) {
      $i++;
      next if ref($pk) ne 'HASH';
      if (defined $pk->{maxTemp} && $pk->{maxTemp} =~ /^-?\d+(?:\.\d+)?$/) {
        my $t = ($pk->{maxTemp} - 2731.5) / 10;
        readingsBulkUpdate($hash, "dev_pack${i}TempC", sprintf("%.1f", $t));
        $tMin = $t if !defined $tMin || $t < $tMin;
      }
      readingsBulkUpdate($hash, "dev_pack${i}Soc", $pk->{socLevel}) if defined $pk->{socLevel};
    }
  }
  readingsBulkUpdate($hash, 'httpState', 'ok');
  readingsEndUpdate($hash, 1);
  my $fl = $p->{faultLevel} // 0;
  my $ie = $p->{is_error} // 0;
  my $tt = defined $tMin ? sprintf(", Akku %.1f C", $tMin) : '';
  if (defined $p->{heatState}) {
    my $hs  = $p->{heatState} ? 1 : 0;
    my $old = $hash->{helper}{heat};
    $hash->{helper}{heat} = $hs;
    ZendureCtl_Notify($hash, 'heat', $hs ? "Akku-Heizung an$tt" : "Akku-Heizung aus$tt")
      if defined $old && $old != $hs;
  }
  my $bad  = ($fl >= AttrVal($name, 'faultMinLevel', 2)) ? 1 : 0;
  my $warn = (!$bad && ($ie || $fl >= AttrVal($name, 'warnMinLevel', 2))) ? 1 : 0;
  ZendureCtl_Alarm($hash, 'fault', $bad,
    "Zendure meldet Fehler (faultLevel $fl, is_error $ie$tt)");
  ZendureCtl_Alarm($hash, 'warn', $warn,
    "Zendure meldet Warnung (faultLevel $fl, is_error $ie$tt) - z.B. Kaelteschutz, Details in der App");
}

sub ZendureCtl_HttpWrite {
  my ($hash, $prop, $val) = @_;
  return ZendureCtl_HttpWriteMulti($hash, { $prop => $val });
}

# Schreibt mehrere Properties in EINEM Befehl (zenSDK /properties/write).
# Der Zendure nimmt einen Wechsel des AC-Modus nur zusammen mit den passenden
# Limits an (z.B. smartMode, acMode, outputLimit, inputLimit gemeinsam).
sub ZendureCtl_HttpWriteMulti {
  my ($hash, $props) = @_;
  my $name = $hash->{NAME};
  my $host = AttrVal($name, 'httpHost', '');
  return "httpHost ist nicht gesetzt: attr $name httpHost <IP des Zendure>" if $host eq '';
  my $sn = $hash->{helper}{sn};
  return "Seriennummer noch unbekannt: erst muss ein HTTP-Report gelesen sein (set $name run, ca. 10 s warten)"
    if !$sn;
  my %p = map { $_ => $props->{$_} + 0 } keys %$props;
  my $prop = join(',', map { "$_=$p{$_}" } sort keys %p);
  my $val  = '';
  my $json = JSON::PP::encode_json({ sn => $sn, properties => \%p });
  HttpUtils_NonblockingGet({
    url      => "http://$host/properties/write",
    timeout  => 8,
    method   => 'POST',
    header   => "Content-Type: application/json",
    data     => $json,
    hash     => $hash,
    prop     => $prop,
    val      => $val,
    callback => \&ZendureCtl_HttpWriteDone,
  });
  return undef;
}

sub ZendureCtl_HttpWriteDone {
  my ($param, $err, $data) = @_;
  my $hash = $param->{hash};
  my $name = $hash->{NAME};
  if ($err) {
    Log3 $name, 2, "$name: HTTP-Write $param->{prop} fehlgeschlagen: $err";
    ZendureCtl_Notify($hash, 'alarm', "Einstellung $param->{prop} konnte nicht gesendet werden: $err");
    return;
  }
  Log3 $name, 3, "$name: HTTP-Write $param->{prop}=$param->{val}: " . ($data // '');
  RemoveInternalTimer($hash, "ZendureCtl_HttpTick");
  InternalTimer(gettimeofday() + 2, "ZendureCtl_HttpTick", $hash);
}

# ---------- Regelung ----------

sub ZendureCtl_Run {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my ($z, $m) = ($hash->{ZDEV}, $hash->{MDEV});
  my $h = $hash->{helper};
  my $now = time;
  my $A = sub { AttrVal($name, $_[0], $_[1]) };

  return ZendureCtl_State($hash, "Device fehlt: " . (!$defs{$z} ? $z : $m))
    if !$defs{$z} || !$defs{$m};

  my %rd = map { $_ => $A->("rd$_", $ZendureCtl_RD{$_}) } keys %ZendureCtl_RD;
  my $iv = $A->('interval', 5);

  # --- Verfuegbarkeit ---
  my $zAge = ZendureCtl_DevAge($z);
  my $offline = $zAge > $A->('offlineSec', 180);
  $offline = 1 if lc(ReadingsVal($z, $rd{Avail}, 'online')) eq 'offline';
  ZendureCtl_Alarm($hash, 'offline', $offline,
    "Zendure ($z) sendet seit " . int($zAge) . " s nichts mehr");

  my $g    = ZendureCtl_Num($m, $rd{Meter});
  my $gAge = ReadingsAge($m, $rd{Meter}, 99999);
  my $stale = (!defined $g || $gAge > $A->('meterStaleSec', 30)) ? 1 : 0;
  ZendureCtl_Alarm($hash, 'meter', $stale,
    "Zaehler ($m) liefert keine aktuellen Werte");

  my $fault = ZendureCtl_Num($z, $rd{Fault});
  ZendureCtl_Alarm($hash, 'fault_mqtt', $fault > 0 ? 1 : 0,
    "Zendure meldet Fehlerstufe $fault") if defined $fault;

  # Akku-Heizung sofort per MQTT erkennen (HTTP-Report kommt nur alle httpInterval s)
  my $hsTxt = ReadingsVal($z, 'heatState', undef);
  if (defined $hsTxt) {
    my $hs  = ($hsTxt =~ /^(1|heating|on)$/i) ? 1 : 0;
    my $old = $h->{heat};
    $h->{heat} = $hs;
    ZendureCtl_Notify($hash, 'heat', $hs ? "Akku-Heizung an" : "Akku-Heizung aus")
      if defined $old && $old != $hs;
  }

  return ZendureCtl_State($hash, "Zendure offline - keine Befehle") if $offline;

  # --- Werte ---
  my $out = ZendureCtl_Num($z, $rd{Out});
  my $pv  = ZendureCtl_Num($z, $rd{Pv});
  my $soc = ZendureCtl_Num($z, $rd{Soc});
  my $vs  = $A->('valueStaleSec', 0);     # 0 = aus (nur sinnvoll, wenn das Geraet zyklisch alles sendet)
  if ($vs > 0) {
    $out = undef if ReadingsAge($z, $rd{Out}, 99999) > $vs;
    $pv  = undef if ReadingsAge($z, $rd{Pv},  99999) > $vs;
  }
  my $mode = ReadingsVal($name, 'mode', 'Nulleinspeisung');
  my $maxOut = $A->('maxOutW', 2400);
  my $invMax = ZendureCtl_Num($z, $rd{InvMax});     # Geraet begrenzt selbst
  $maxOut = $invMax if defined $invMax && $invMax > 0 && $invMax < $maxOut;
  my $maxIn  = $A->('maxInW', 2400);
  my $hyst   = $A->('hystW', 10);
  my $maxInt = $A->('maxInterval', 60);

  # --- kWh-Zaehler (Summen, monoton) ---
  my %kwh;
  my $dt = defined $h->{lastTs} ? $now - $h->{lastTs} : 0;
  $dt = 0 if $dt < 0 || $dt > 3 * $iv + 5;
  $h->{lastTs} = $now;
  if ($dt > 0) {
    foreach my $k (qw(Pv Pv1 Pv2 Pv3 Pv4 Charge Discharge Out AcIn)) {
      my $p = ZendureCtl_Num($z, $rd{$k});
      next if !defined $p || $p < 0;
      # voller Genauigkeit im Speicher summieren, nur zur Anzeige runden
      # (sonst gehen bei kurzem Intervall kleine Leistungen durch die Rundung verloren)
      my $acc = $h->{kwhAcc}{$k};
      $acc = ReadingsNum($name, "kwh$k", 0) if !defined $acc;
      $acc += $p * $dt / 3600000;
      $h->{kwhAcc}{$k} = $acc;
      $kwh{"kwh$k"} = sprintf("%.4f", $acc);
    }
  }

  if ($mode eq 'Nulleinspeisung') {
    my %have = (Out => $out, Pv => $pv, Soc => $soc);
    my @miss = grep { !defined $have{$_} } qw(Out Pv Soc);
    if (@miss) {
      readingsBeginUpdate($hash);
      readingsBulkUpdate($hash, $_, $kwh{$_}) for keys %kwh;
      readingsBulkUpdate($hash, 'state', "Readings fehlen/veraltet: " . join(",", map { $rd{$_} } @miss));
      readingsEndUpdate($hash, 1);
      return;
    }
  }

  # --- Schutz-Flags mit Hysterese ---
  my $reserve = $A->('reserveSoc', 10);
  my $devMin  = ZendureCtl_Num($z, $rd{MinSoc});    # Min-SoC im Geraet gilt, wenn hoeher
  $reserve = $devMin if defined $devMin && $devMin > $reserve;
  my $fullOn  = $A->('socFullOn', 99);
  my $fullOff = $A->('socFullOff', 97);
  my ($oldP, $oldF) = ($h->{protect} // 0, $h->{full} // 0);
  if (defined $soc) {
    $h->{protect} = 1 if $soc <= $reserve;
    $h->{protect} = 0 if $soc >= $reserve + $A->('protectHyst', 3);
    $h->{full}    = 1 if $soc >= $fullOn;
    $h->{full}    = 0 if $soc <= $fullOff;
  }
  $h->{protect} //= 0;
  $h->{full}    //= 0;
  if (defined $soc) {
    ZendureCtl_Notify($hash, 'protect', $h->{protect}
      ? sprintf("Akku-Schutz aktiv (SoC %d %%): %s", $soc,
          $A->('protectCharge', 1) ? "keine Abgabe, PV laedt den Akku" : "Abgabe nur noch aus PV, keine Akku-Entladung")
      : sprintf("Akku-Schutz beendet (SoC %d %%)", $soc)) if $oldP != $h->{protect};
    ZendureCtl_Notify($hash, 'full', $h->{full}
      ? sprintf("Akku voll (SoC %d %%): PV wird durchgereicht", $soc)
      : sprintf("Akku nicht mehr voll (SoC %d %%): normale Regelung", $soc)) if $oldF != $h->{full};
  }

  # --- SoC-Kalibrierung: Geraet hebt seine Grenzen auf, das Modul auch ---
  my $calib = ($A->('calibPause', 1)
               && ZendureCtl_Norm(ReadingsVal($z, $rd{SocStatus}, '')) =~ /calibrat/) ? 1 : 0;
  my $calibAcW = $A->('calibAcW', 0);
  if ($calib != ($h->{calib} // 0)) {
    $h->{calib} = $calib;
    $h->{sent}  = {};
    $h->{sentT} = {};
    $h->{calibTop} = 0;
    $h->{calibIdleSince} = undef;
    ZendureCtl_Notify($hash, 'mode', $calib
      ? ($calibAcW > 0 ? "SoC-Kalibrierung laeuft: Ladephase, Zendure laedt aus dem Netz (max. $calibAcW W) bis 100 %"
                       : "SoC-Kalibrierung laeuft: Ladephase, keine Abgabe bis der Akku voll ist")
      : "SoC-Kalibrierung beendet: normale Regelung");
  }
  # Phase: erst laden bis calibTopSoc und bis der Akku nicht mehr laedt (Zellausgleich vorbei),
  # danach Entladen freigeben (Nulleinspeisung ohne SoC-Grenzen)
  if ($calib && !$h->{calibTop}) {
    my $chg = ZendureCtl_Num($z, $rd{Charge}) // 0;
    if (ReadingsNum($name, 'dev_socLimit', -1) == 1 && ReadingsAge($name, 'dev_socLimit', 99999) < 120
        && defined $soc && $soc >= 95) {
      $h->{calibIdleSince} = $now - $A->('calibIdleSec', 300);   # Firmware meldet voll: sofort freigeben
    }
    if ((defined $soc && $soc >= $A->('calibTopSoc', 100) && $chg <= $A->('calibIdleW', 10))
        || ($h->{calibIdleSince} && ReadingsNum($name, 'dev_socLimit', -1) == 1)) {
      $h->{calibIdleSince} //= $now;
      if ($now - $h->{calibIdleSince} >= $A->('calibIdleSec', 300)) {
        $h->{calibTop} = 1;
        $h->{sentT} = {};
        ZendureCtl_Notify($hash, 'mode', sprintf(
          "SoC-Kalibrierung: Akku voll (SoC %d %%, laedt nicht mehr), Entladen freigegeben (Nulleinspeisung ohne SoC-Grenze)", $soc));
      }
    }
    else {
      $h->{calibIdleSince} = undef;
    }
  }
  my $calibChg = ($calib && !$h->{calibTop}) ? 1 : 0;
  my $calibDis = ($calib &&  $h->{calibTop}) ? 1 : 0;
  my $protEff = $h->{protect} && !$calib;
  my $fullEff = $h->{full}    && !$calib;

  # --- Waechter: warnt, wenn ein Zustand zu lange dauert (greift nicht ein) ---
  foreach my $w (['calib',  $calib,                     'watchCalibH',  48, 'SoC-Kalibrierung laeuft seit %d Stunden'],
                 ['heat',   ($h->{heat} // 0),          'watchHeatH',   24, 'Akku-Heizung ist seit %d Stunden an'],
                 ['lowSoc', ($h->{protect} && !$calib), 'watchLowSocH', 24, 'SoC liegt seit %d Stunden unter der Reserve/minSoc']) {
    my ($k, $active, $attrN, $def, $txt) = @$w;
    my $lim = $A->($attrN, $def);
    if ($active) { $h->{watchSince}{$k} //= $now } else { $h->{watchSince}{$k} = undef }
    my $dur = $active ? $now - $h->{watchSince}{$k} : 0;
    ZendureCtl_Alarm($hash, "watch_$k", ($lim > 0 && $active && $dur >= $lim * 3600) ? 1 : 0,
      sprintf($txt, int($dur / 3600)) . " - bitte pruefen (Notaus: set $name control off)");
  }

  # --- Sollwert Ausgang ---
  # gain: Anteil der Abweichung, der pro Zyklus korrigiert wird (Daempfung gegen Aufschwingen)
  my $gain = $A->('gain', 0.5);
  # grosse Abweichung (z.B. Ofen aus/an): schneller nachziehen, nahe am Ziel ruhig bleiben
  if (defined $g && abs($g - $A->('targetGridW', 10)) > $A->('gainFastW', 100)) {
    $gain = $A->('gainFast', 0.9);
  }
  $gain = 0.1 if $gain < 0.1;
  $gain = 1   if $gain > 1;

  # Basis fuer die Nulleinspeisung: der zuletzt gesendete Sollwert, nicht die gemessene Abgabe.
  # outputHomePower kommt per MQTT nur alle paar Sekunden und hinkt hinterher; mit dem
  # veralteten Messwert schiesst die Regelung bei grossen Lastspruengen ueber (Zickzack).
  # Nach einem Befehl wird settleSec gewartet, bis der Zendure nachgezogen hat.
  my ($zeBase, $zeHold) = ($out, 0);
  {
    my $ls  = $h->{sent}{out};
    my $lsT = $h->{sentT}{out} // 0;
    if (defined $ls && ReadingsVal($name, 'control', 'off') eq 'on') {
      my $settle = $A->('settleSec', 6);
      # Nur nach einem grossen Schritt warten. Kleine Korrekturen halten nichts auf.
      # Kippt die Netzabweichung waehrenddessen gross in die Gegenrichtung (z.B. Foehn
      # direkt nach dem Hochregeln wieder aus), sofort reagieren.
      my $step = $h->{lastStep} // 0;
      my $dev  = defined $g ? $g - $A->('targetGridW', 10) : 0;
      my $fastW = $A->('gainFastW', 100);
      $zeHold = 1 if $now - $lsT < $settle && abs($step) > $fastW
                  && !(abs($dev) > $fastW && $dev * $step < 0);
      $zeBase = $ls;
      # Kann der Zendure den Sollwert nicht liefern (Akku leer, Leistungsgrenze),
      # nach dem Nachziehen die echte Abgabe als Basis nehmen
      if (defined $out) {
        my $outT = $now - ReadingsAge($z, $rd{Out}, 0);
        $zeBase = $out if $outT > $lsT + $settle && abs($out - $ls) > $A->('followW', 80);
      }
    }
  }
  my $soll = 0;
  my $why = '';
  my $reason = 'zero_export';
  if ($stale) {
    $soll = $A->('staleSafeW', 0);
    $why = ' (Zaehler veraltet)';
    $reason = 'meter_stale';
  }
  elsif ($calibChg) {
    $soll = 0;
    $why = ' (Kalibrierung: laden)';
    $reason = 'calib_charge';
  }
  elsif ($calibDis) {
    $soll = $zeHold ? $zeBase : ($zeBase // 0) + $gain * ($g - $A->('targetGridW', 10));
    $why = ' (Kalibrierung: entladen)';
    $reason = 'calib_discharge';
  }
  elsif ($mode eq 'Manuell') {
    $soll = ReadingsNum($name, 'manualW', 0);
    $reason = 'manual';
  }
  elsif ($mode eq 'Laden_Fokus') {
    $soll = 0;
    $reason = 'charge_focus';
  }
  else {
    # targetGridW: gewuenschter Netzwert (+ leichter Bezug, - bewusst Einspeisung)
    $soll = $zeHold ? $zeBase : $zeBase + $gain * ($g - $A->('targetGridW', 10));
    $why .= ' (wartet auf Zendure)' if $zeHold;
    if ($fullEff && defined $pv && $soll < $pv) {
      $soll = $pv;
      $why .= ' (Akku voll: PV durchreichen)';
      $reason = 'battery_full';
    }
  }
  if ($protEff && $mode ne 'Laden_Fokus') {
    if ($A->('protectCharge', 1)) {
      # Schutz: nichts abgeben, damit die PV den Akku wieder ueber die Reserve laedt
      $soll = 0;
      $why .= ' (Schutz: PV laedt Akku)';
      $reason = 'protect_low_soc';
    }
    elsif (defined $pv && $soll > $pv) {
      $soll = $pv;
      $why .= ' (Schutz: nur PV)';
      $reason = 'protect_low_soc';
    }
  }
  $soll = ZendureCtl_Clamp($soll, 0, $maxOut);

  # --- AC-Ueberschussladen ---
  my $acManage = ReadingsVal($name, 'acCharge', 'off') eq 'on' ? 1 : 0;
  my $ac = $h->{ac};
  my $acOld = $ac->{state};
  my $inTarget;
  if ($acManage && $mode eq 'Nulleinspeisung' && !$stale && defined $soc) {
    my $export = -$g;
    my $socSet = ZendureCtl_Num($z, $rd{SocSet});
    $socSet = 100 if !defined $socSet;
    my $delay = $A->('acDelay', 120);
    if ($ac->{state} eq 'idle') {
      if ($export >= $A->('acStartW', 300) && $soc < $socSet - 1) {
        $ac->{since} //= $now;
        if ($now - $ac->{since} >= $delay) {
          $ac->{state} = 'charging';
          $ac->{since} = undef;
          $ac->{in} = 0;
        }
      } else {
        $ac->{since} = undef;
      }
    }
    if ($ac->{state} eq 'charging') {
      my $cur = ZendureCtl_Num($z, $rd{AcIn});
      $cur = $ac->{in} // 0 if !defined $cur;
      my $new = ZendureCtl_Clamp($cur + $export - $A->('acBufferW', 30), 0, $maxIn);
      if ($soc >= $socSet) {
        $ac->{state} = 'idle'; $ac->{since} = undef;
        $ac->{reason} = "Ziel-SoC erreicht (SoC " . int($soc) . " %)";
      }
      elsif ($new < $A->('acStopW', 50)) {
        $ac->{since} //= $now;
        if ($now - $ac->{since} >= $delay) {
          $ac->{state} = 'idle'; $ac->{since} = undef;
          $ac->{reason} = "Einspeisung zu gering";
        }
      }
      else {
        $ac->{since} = undef;
      }
      $ac->{in} = $new;
      $inTarget = $new if $ac->{state} eq 'charging';
    }
  }
  elsif ($ac->{state} eq 'charging') {
    $ac->{state} = 'idle'; $ac->{since} = undef;
    $ac->{reason} = "Modus, Zaehler oder acCharge passen nicht mehr";
  }
  if ($ac->{state} eq 'charging') {
    $soll = 0;
    $why .= ' (AC-Laden)';
    $reason = 'ac_charge';
  }
  if ($acOld ne $ac->{state}) {
    ZendureCtl_Notify($hash, 'ac', $ac->{state} eq 'charging'
      ? sprintf("AC-Laden gestartet: Einspeisung %d W, SoC %d %%", -$g, $soc)
      : "AC-Laden beendet: " . ($ac->{reason} // 'Bedingung entfallen'));
  }

  # --- Kalibrierung aus dem Netz (nur mit calibAcW > 0) ---
  if ($calibChg && $calibAcW > 0) {
    if (ReadingsVal($name, 'control', 'off') eq 'on') {
      # Input mode + Input-Limit (gemeinsamer Befehl), Ruecksetzen nach Ende ueber acTouched
      ZendureCtl_AcSet($hash, 1, $calibAcW, 0, \%rd, $hyst, $maxInt);
      $h->{acTouched} = 1;
    }
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, $_, $kwh{$_}) for keys %kwh;
    readingsBulkUpdate($hash, 'gridW', defined $g ? $g : 'n/a');
    readingsBulkUpdate($hash, 'calibration', 1);
    readingsBulkUpdate($hash, 'reason', 'calib_charge');
    readingsBulkUpdate($hash, 'sollW', 0);
    readingsBulkUpdate($hash, 'state', sprintf("Kalibrierung - Laden aus dem Netz max. %d W | Netz %s W | SoC %s%%",
      $calibAcW, defined $g ? int($g) : '?', defined $soc ? int($soc) : '?'));
    readingsEndUpdate($hash, 1);
    return;
  }

  # --- AC-Heizen: Heizung aktiv, aber keine PV -> Input mode mit kleinem Limit ---
  my $acHeatOld = $h->{acHeat} // 0;
  if ($A->('acHeat', 1) && ($h->{heat} // 0)) {
    my $pvNow = defined $pv ? $pv : 0;
    my $pvMin = $A->('acHeatPvW', 50);
    $h->{acHeat} = 1 if !$h->{acHeat} && $pvNow < $pvMin;
    $h->{acHeat} = 0 if  $h->{acHeat} && $pvNow >= $pvMin + 50;
  }
  else {
    $h->{acHeat} = 0;
  }
  $h->{acHeat} //= 0;
  if ($acHeatOld != $h->{acHeat}) {
    ZendureCtl_Notify($hash, 'heat', $h->{acHeat}
      ? sprintf("AC-Heizen gestartet: keine PV, Zendure heizt aus dem Netz (max. %d W)", $A->('acHeatW', 100))
      : "AC-Heizen beendet: " . (($h->{heat} // 0) ? "PV reicht wieder" : "Heizung aus"));
  }
  if ($h->{acHeat}) {
    $soll = 0;
    $why .= ' (AC-Heizen)';
    $reason = 'ac_heat';
  }

  # --- Winter-Volladen: in den eingestellten Monaten einmal pro Intervall aus dem Netz auf 100 % ---
  # lastFull merken, egal wodurch 100 % erreicht wurden (PV, HEMS, Netz)
  if (defined $soc && $soc >= 100) {
    $h->{lastFullTs} = $now;
    readingsSingleUpdate($hash, 'lastFull', FmtDateTime($now), 0)
      if $now - (time_str2num(ReadingsVal($name, 'lastFull', '1970-01-01 00:00:00')) // 0) > 600;
  }
  # Reading kann auch per setreading gesetzt werden (z.B. nach Volladen mit HEMS)
  my $lfR = time_str2num(ReadingsVal($name, 'lastFull', '1970-01-01 00:00:00')) // 0;
  $h->{lastFullTs} = $lfR if !defined $h->{lastFullTs} || $lfR > $h->{lastFullTs};
  my $fcMonths = $A->('fullChargeMonths', '11,12,1,2');
  my @lt = localtime($now);
  my $today = sprintf("%04d-%02d-%02d", $lt[5] + 1900, $lt[4] + 1, $lt[3]);
  my $fcW = $A->('fullChargeW', 800);
  $h->{fc} //= 0;
  my $fcOld = $h->{fc};
  if (!$h->{fc}) {
    my %mon = map { $_ => 1 } split(/\s*,\s*/, $fcMonths);
    my $due = ($now - $h->{lastFullTs}) >= $A->('fullChargeDays', 14) * 86400;
    if ($fcMonths ne '' && $mon{$lt[4] + 1} && $lt[2] == $A->('fullChargeHour', 1)
        && $due && !$calib && !$stale && defined $soc && $soc < 100 && $fcW > 0
        && ($h->{fcTry} // '') ne $today) {
      $h->{fc} = 1;
      $h->{fcTry} = $today;
      $h->{fcStart} = $now;
      $h->{fcAcSeen} = 0;
      $h->{fcIdleSince} = undef;
      my $ago = $h->{lastFullTs} > 0 ? sprintf("vor %d Tagen", int(($now - $h->{lastFullTs}) / 86400)) : "noch nicht erfasst";
      ZendureCtl_Notify($hash, 'mode', sprintf(
        "Winter-Volladen gestartet: SoC %d %%, letzte 100 %% %s, lade aus dem Netz (max. %d W)",
        $soc, $ago, $fcW));
    }
  }
  else {
    my $acInNow = ZendureCtl_Num($z, $rd{AcIn}) // 0;
    $h->{fcAcSeen} = 1 if $acInNow > 20;
    my $chg = ZendureCtl_Num($z, $rd{Charge}) // 0;
    my $end;
    if ($calib) {
      $end = "Kalibrierung des Zendure hat begonnen";
    }
    elsif (ReadingsNum($name, 'dev_socLimit', -1) == 1
           && $now - ReadingsAge($name, 'dev_socLimit', 99999) > $h->{fcStart}
           && $now - $h->{fcStart} > 120) {
      $end = "fertig, Firmware meldet Akku voll (socLimit 1)";
    }
    elsif (defined $soc && $soc >= 100 && $chg <= $A->('calibIdleW', 10)) {
      $h->{fcIdleSince} //= $now;
      $end = "fertig, Akku voll (100 %)" if $now - $h->{fcIdleSince} >= $A->('calibIdleSec', 300);
    }
    else {
      $h->{fcIdleSince} = undef;
    }
    if (!$end && !$h->{fcAcSeen} && $now - $h->{fcStart} >= 900) {
      $end = "abgebrochen: Zendure nimmt keinen Strom aus dem Netz an (nach 15 Min. gridInputPower 0 W)";
    }
    if (!$end && $now - $h->{fcStart} >= $A->('fullChargeMaxH', 8) * 3600) {
      $end = sprintf("abgebrochen: nach %d Stunden nicht voll (SoC %s %%)",
        $A->('fullChargeMaxH', 8), defined $soc ? int($soc) : '?');
    }
    if ($end) {
      $h->{fc} = 0;
      ZendureCtl_Notify($hash, 'mode', "Winter-Volladen $end");
    }
  }
  if ($h->{fc}) {
    $soll = 0;
    $why .= ' (Winter-Volladen)';
    $reason = 'full_charge';
  }

  # --- Netzladen (set gridCharge): aus dem Netz laden bis Ziel-SoC, off oder Hoechstdauer ---
  if (!$h->{gc} && ReadingsVal($name, 'gridCharge', 'off') ne 'off') {
    # z.B. nach FHEM-Neustart: Netzladen ist nicht mehr aktiv, Zendure sicher zurueckstellen
    readingsSingleUpdate($hash, 'gridCharge', 'off', 1);
    $h->{acTouched} = 1;
  }
  if (my $gc = $h->{gc}) {
    my $acInNow = ZendureCtl_Num($z, $rd{AcIn}) // 0;
    $gc->{seen} = 1 if $acInNow > 20;
    my $tgt = $gc->{soc};
    my $socSet = ZendureCtl_Num($z, $rd{SocSet});
    $tgt = $socSet if defined $socSet && $socSet > 0 && $socSet < $tgt;   # Geraet laedt nicht hoeher
    my $maxH = $A->('gridChargeMaxH', 8);
    my $end;
    if ($calib) {
      $end = "abgebrochen: Kalibrierung des Zendure hat begonnen";
    }
    elsif (defined $soc && $soc >= $tgt) {
      $end = sprintf("fertig: Ziel-SoC %d %% erreicht", $tgt);
    }
    elsif (!$gc->{seen} && $now - $gc->{start} >= 900) {
      $end = "abgebrochen: Zendure nimmt keinen Strom aus dem Netz an (nach 15 Min. gridInputPower 0 W)";
    }
    elsif ($maxH > 0 && $now - $gc->{start} >= $maxH * 3600) {
      $end = sprintf("abgebrochen: Hoechstdauer %d Stunden erreicht (SoC %s %%)",
        $maxH, defined $soc ? int($soc) : '?');
    }
    if ($end) {
      delete $h->{gc};
      readingsSingleUpdate($hash, 'gridCharge', 'off', 1);
      ZendureCtl_Notify($hash, 'ac', "Netzladen $end");
    }
    else {
      $gc->{w} = $maxIn if $gc->{w} > $maxIn;
      $soll = 0;
      $why .= " (Netzladen $gc->{w} W bis $tgt %)";
      $reason = 'grid_charge';
    }
  }

  # --- AC-Test: kurz aus dem Netz laden, um das AC-Laden zu pruefen ---
  if (my $t = $h->{acTest}) {
    my $acInNow = ZendureCtl_Num($z, $rd{AcIn}) // 0;
    $t->{max} = $acInNow if $acInNow > ($t->{max} // 0);
    if ($now >= $t->{until} || $calib) {
      delete $h->{acTest};
      ZendureCtl_Notify($hash, 'mode', sprintf("AC-Test beendet: hoechste Netzladeleistung %d W (Vorgabe %d W) - %s",
        $t->{max} // 0, $t->{w}, ($t->{max} // 0) > 20 ? "AC-Laden funktioniert" : "Zendure hat KEINEN Netzstrom angenommen"));
    }
    else {
      $soll = 0;
      $why .= ' (AC-Test)';
      $reason = 'ac_test';
    }
  }

  # --- Befehle senden ---
  my $sent = 0;
  my $control = ReadingsVal($name, 'control', 'off') eq 'on';

  if ($control && !$h->{initDone}) {
    my @done;
    foreach my $c (split(/\s*,\s*/, $A->('initCmds', ''))) {
      next if $c eq '';
      my $r = fhem("set $z $c");
      Log3 $name, 2, "$name: initCmd '$c' -> $r" if $r;
      push @done, $c if !$r;
    }
    $h->{initDone} = 1;
    ZendureCtl_Notify($hash, 'control', "Init-Befehle gesendet: " . join(", ", @done)) if @done;
  }

  # Init-Werte dauerhaft absichern (z.B. smartMode ON nach Geraete-Neustart)
  if ($control && $h->{initDone}) {
    foreach my $c (split(/\s*,\s*/, $A->('initCmds', ''))) {
      my ($cn, $cv) = split(/\s+/, $c, 2);
      next if !defined $cn || !defined $cv || $cn eq '';
      my $curv = ReadingsVal($z, $cn, undef);
      next if !defined $curv;
      next if ZendureCtl_Norm($curv) eq ZendureCtl_Norm($cv);
      if (ZendureCtl_Push($hash, "init_$cn", $cn, $cv, 0, 300, undef)) {
        $sent++;
        ZendureCtl_Notify($hash, 'control',
          "Geraet-Einstellung korrigiert: $cn war $curv, gesetzt auf $cv");
      }
    }
  }

  # --- minSoc je nach Jahreszeit ---
  my $msMonths = $A->('minSocWinterMonths', '');
  if ($control && $msMonths ne '' && !$calib) {
    my %wm = map { $_ => 1 } split(/\s*,\s*/, $msMonths);
    my $mon = (localtime($now))[4] + 1;
    my $want = $wm{$mon} ? $A->('minSocWinter', 50) : $A->('minSocSummer', 10);
    my $curMs = ZendureCtl_Num($z, $rd{MinSoc});
    if (defined $curMs && $curMs != $want) {
      if (ZendureCtl_Push($hash, 'minSoc', $A->('cmdMinSoc', 'minSoc'), int($want), 0, 600, $curMs)) {
        $sent++;
        ZendureCtl_Notify($hash, 'mode', sprintf("minSoc %s: %d %% -> %d %%",
          $wm{$mon} ? 'Winter' : 'Sommer', $curMs, $want));
      }
    }
  }

  my $curOut = ZendureCtl_Num($z, $rd{OutLimit});
  my $gc = $h->{gc};
  $sent += ($h->{acTest} || $gc || $h->{fc} || $h->{acHeat}) && $A->('httpHost', '') ne '' ? 0 : ZendureCtl_Push($hash, 'out', $A->('cmdOut', 'outputLimit'),
                           int($soll), $hyst, $maxInt, $curOut);

  my $acTest = $h->{acTest};
  $h->{acTouched} = 1 if $control && ($ac->{state} eq 'charging' || $h->{acHeat} || $h->{fc} || $acTest || $gc);

  if (!$acManage && ($h->{acHeat} || $h->{fc} || $acTest || $gc)) {
    # AC-Test / Netzladen / Winter-Volladen / AC-Heizen ohne AC-Ueberschussladen
    my $inW = $acTest ? $acTest->{w} : $gc ? $gc->{w} : $h->{fc} ? $fcW : $A->('acHeatW', 100);
    $sent += ZendureCtl_AcSet($hash, 1, $inW, 0, \%rd, $hyst, $maxInt);
  }
  elsif (!$acManage && $h->{acTouched}) {
    # AC-Laden vorbei: Zendure sicher zurueck in den Ausgabe-Modus
    $sent += ZendureCtl_AcSet($hash, 0, 0, int($soll), \%rd, $hyst, $maxInt);
    my $curMode = ReadingsVal($z, $rd{AcMode}, '');
    $h->{acTouched} = 0 if $control && (($h->{acTryDir} // '') eq 'out' && ($h->{acTries} // 0) >= 3
      && $now - ($h->{acSetT} // 0) >= $A->('acResendSec', 60));
    $h->{acTouched} = 0 if $control
      && ZendureCtl_Norm($curMode) !~ /input/ && $curMode ne '1'
      && (ZendureCtl_Num($z, $rd{AcIn}) // 0) <= 20
      && (ZendureCtl_Num($z, $rd{InLimit}) // 0) == 0;
  }

  if ($acManage) {
    my $wantIn = ($ac->{state} eq 'charging' || $h->{acHeat} || $h->{fc} || $acTest || $gc) ? 1 : 0;
    my $inVal = defined $inTarget ? int($inTarget) : 0;
    $inVal = int($A->('acHeatW', 100)) if $h->{acHeat} && $inVal < $A->('acHeatW', 100);
    $inVal = int($fcW) if $h->{fc} && $inVal < $fcW;
    $inVal = int($gc->{w}) if $gc;
    $inVal = int($acTest->{w}) if $acTest;
    $sent += ZendureCtl_AcSet($hash, $wantIn, $inVal, int($soll), \%rd, $hyst, $maxInt);
  }

  # --- Readings ---
  my $txt = sprintf("%s: Soll %d W | Netz %s W | SoC %s%%%s%s",
    $mode, $soll, defined $g ? int($g) : '?', defined $soc ? int($soc) : '?',
    $why, $control ? '' : ' [Testlauf]');
  readingsBeginUpdate($hash);
  readingsBulkUpdate($hash, $_, $kwh{$_}) for keys %kwh;
  readingsBulkUpdate($hash, 'sollW', int($soll));
  readingsBulkUpdate($hash, 'gridW', defined $g ? $g : 'n/a');
  my $acSt = $acTest ? 'test' : $gc ? 'gridcharge' : $h->{fc} ? 'fullcharge' : $h->{acHeat} ? 'heat' : $ac->{state};
  readingsBulkUpdate($hash, 'acState', $acSt);
  readingsBulkUpdate($hash, 'protect', $h->{protect});
  readingsBulkUpdate($hash, 'full', $h->{full});
  readingsBulkUpdate($hash, 'calibration', $calib);
  readingsBulkUpdate($hash, 'acHeat', $h->{acHeat});
  readingsBulkUpdate($hash, 'reason', $reason);
  readingsBulkUpdate($hash, 'fullCharge', $h->{fc});
  readingsBulkUpdate($hash, 'lastSentW', $h->{sent}{out}) if defined $h->{sent}{out};
  readingsBulkUpdate($hash, 'state', $txt);
  readingsEndUpdate($hash, 1);
  return;
}

1;

=pod
=item device
=item summary Regelung fuer Zendure SolarFlow 2400 Pro (Nulleinspeisung, Modi, Schutz, AC-Laden)
=item summary_DE Regelung fuer Zendure SolarFlow 2400 Pro (Nulleinspeisung, Modi, Schutz, AC-Laden)
=begin html

<a id="ZendureCtl"></a>
<h3>ZendureCtl</h3>
<ul>
Control for the Zendure SolarFlow 2400 Pro: zero export based on a Shelly meter, three modes, battery protection, AC surplus charging, kWh counters, alarms and notifications. Values are read from the Zendure MQTT2_DEVICE and commands are sent with <code>set &lt;MQTT2_DEVICE&gt; ...</code>.<br><br>
<a id="ZendureCtl-define"></a>
<b>Define</b>
<ul>
<code>define &lt;name&gt; ZendureCtl &lt;MQTT2_DEVICE&gt; &lt;Shelly-Device&gt;</code><br>
Example: <code>define Zendure_Regler ZendureCtl MQTT2_Zendure MQTT2_ShellyPro3EM</code>
</ul><br>
<a id="ZendureCtl-set"></a>
<b>Set</b>
<ul>
<a id="ZendureCtl-set-mode"></a>
<li>mode Manuell|Nulleinspeisung|Laden_Fokus<br>Operating mode. Manuell: fixed value from manualW. Nulleinspeisung: dynamic zero-export control. Laden_Fokus: output fixed at 0 W.</li>
<a id="ZendureCtl-set-manualW"></a>
<li>manualW &lt;Watt&gt;<br>Fixed watt value for mode Manuell.</li>
<a id="ZendureCtl-set-acCharge"></a>
<li>acCharge on|off<br>Enables or disables automatic AC surplus charging. When switched off the Zendure is returned to normal mode and the input limit set to 0.</li>
<a id="ZendureCtl-set-control"></a>
<li>control on|off<br>off = dry run: the module calculates but sends nothing. on = commands are sent. Default off.</li>
<a id="ZendureCtl-set-acTest"></a>
<li>acTest &lt;Watt&gt;<br>Test of grid charging: charges for 2 minutes from the grid with the given power (default 300 W), then switches back. The result (highest grid input) is reported. Requires control on.</li>
<a id="ZendureCtl-set-gridCharge"></a>
<li>gridCharge &lt;Watt&gt; [&lt;target SoC&gt;] | off<br>Charges the battery from the grid with the given power (50-2400 W, capped at maxInW), output limit 0. Ends automatically when the target SoC is reached (second parameter, otherwise attribute gridChargeSoc, default 100; never above the device socSet), after gridChargeMaxH hours, after 15 minutes without any grid input, when a device calibration starts, with <code>gridCharge off</code> or with <code>control off</code>. Afterwards the device is switched back to Output mode with input limit 0. Requires control on. Not persistent: after a FHEM restart grid charging is off. Example: <code>set Zendure_Regler gridCharge 800 80</code></li>
<a id="ZendureCtl-set-run"></a>
<li>run<br>Runs one control cycle immediately.</li>
<a id="ZendureCtl-set-gridReverse"></a>
<li>gridReverse 0|1|2<br>Reverse flow setting of the device, sent via the HTTP interface (httpHost required). 1 = "Allow backflow" is verified; 0 and 2 are undocumented, test carefully.</li>
<a id="ZendureCtl-set-gridOffMode"></a>
<li>gridOffMode Normal|Sparmodus|Aus<br>Off-grid socket of the device, sent via the HTTP interface. Normal = 0, Sparmodus (economic) = 1, Aus (switch off) = 2.</li>
</ul><br>
<a id="ZendureCtl-readings"></a>
<b>Readings</b>
<ul>
<li>state: short text with mode, setpoint, grid value and SoC</li>
<li>sollW: calculated output limit setpoint in W</li>
<li>lastSentW: last output limit sent in W</li>
<li>gridW: last grid value read from the Shelly</li>
<li>acState: idle, charging (AC surplus charging), test (acTest running), gridcharge (gridCharge running), fullcharge (winter full charge), heat (AC heating)</li>
<li>gridCharge: off or the input power in W while gridCharge is running</li>
<li>protect / full: 1 while battery protection / full state is active</li>
<li>calibration: 1 while the device runs its SoC calibration (see calibPause)</li>
<li>acHeat: 1 while the module lets the device heat from the grid (see attribute acHeat)</li>
<li>fullCharge: 1 while the winter full charge runs; lastFull: when the SoC last reached 100 %</li>
<li>reason: why the setpoint has its current value: full_charge, zero_export, battery_full, protect_low_soc, ac_charge, ac_test, grid_charge, ac_heat, calib_charge, calib_discharge, meter_stale, manual, charge_focus</li>
<li>lastEvent: last reported event</li>
<li>alarm_offline / alarm_meter / alarm_fault / alarm_warn: 1 while the respective alarm is active (alarm_warn: is_error, or faultLevel from warnMinLevel up to below faultMinLevel, e.g. low temperature protection)</li>
<li>kwhPv, kwhPv1-kwhPv4, kwhCharge, kwhDischarge, kwhOut, kwhAcIn: accumulated energy in kWh (monotonic)</li>
<li>dev_*, httpState: additional values from the HTTP interface (raw device values)</li>
<li>dev_packNTempC / dev_packNSoc: battery pack temperature in &deg;C and SoC, if the report contains packData</li>
<li>dev_hubTempC: device temperature in &deg;C (hyperTmp); dev_heatState: 1 while battery self-heating is active</li>
</ul><br>
<a id="ZendureCtl-attr"></a>
<b>Attributes</b>
<ul>
<a id="ZendureCtl-attr-disable"></a>
<li>disable 0|1<br>Switches the module off completely: no calculation, no commands to the Zendure. Default 0.</li>
<a id="ZendureCtl-attr-interval"></a>
<li>interval &lt;Sekunden&gt;<br>Seconds between two control cycles. Smaller = faster reaction. Minimum 2, default 5.</li>
<a id="ZendureCtl-attr-targetGridW"></a>
<li>targetGridW &lt;Watt&gt;<br>Grid value at the Shelly that the control aims for. Positive = slight import (default 10), 0 = exactly zero, negative = deliberate export. Example: -50 always feeds 50 W more than the house consumes.</li>
<a id="ZendureCtl-attr-gain"></a>
<li>gain &lt;0.1-1&gt;<br>Damping of the zero-export control: share of the grid deviation corrected per cycle. 1 = full correction (fast, may oscillate), 0.5 = half (calm). Default 0.5. With a small gain, keep hystW small as well (e.g. 10-15), otherwise small deviations are not corrected.</li>
<a id="ZendureCtl-attr-gainFast"></a>
<li>gainFast &lt;0.1-1&gt; / gainFastW &lt;Watt&gt;<br>If the grid deviation from targetGridW is larger than gainFastW (default 100 W, e.g. oven switched off), gainFast (default 0.9) is used instead of gain, so large load jumps are followed quickly while the control stays calm near the target.</li>
<a id="ZendureCtl-attr-settleSec"></a>
<li>settleSec &lt;Sekunden&gt; / followW &lt;Watt&gt;<br>Zero-export control works from the last sent output limit (the measured output arrives late via MQTT). After a large new limit (step above gainFastW) it waits settleSec seconds (default 6) for the device to follow, unless the grid deviation becomes large in the opposite direction. If the measured output then still differs by more than followW (default 80 W), e.g. at the power limit or with an empty battery, the measured output is used as base.</li>
<a id="ZendureCtl-attr-valueStaleSec"></a>
<li>valueStaleSec &lt;Sekunden&gt;<br>If greater than 0, the output and PV readings are treated as invalid when older than this. Then the zero-export control sends nothing. 0 = off (default).</li>
<a id="ZendureCtl-attr-hystW"></a>
<li>hystW &lt;Watt&gt;<br>Hysteresis: a new limit is only sent if it differs by more than this from the current one (a limit of 0 is always sent). Default 10.</li>
<a id="ZendureCtl-attr-maxOutW"></a>
<li>maxOutW &lt;Watt&gt;<br>Upper bound for the output limit. Default 2400. The device reading inverseMaxPower also limits it.</li>
<a id="ZendureCtl-attr-maxInW"></a>
<li>maxInW &lt;Watt&gt;<br>Upper bound for the input limit when AC charging. Default 2400.</li>
<a id="ZendureCtl-attr-maxInterval"></a>
<li>maxInterval &lt;Sekunden&gt;<br>The setpoint is re-sent after at most this many seconds even if unchanged. Default 60.</li>
<a id="ZendureCtl-attr-reserveSoc"></a>
<li>reserveSoc &lt;Prozent&gt;<br>Battery protection: at or below this SoC protection is active (see protectCharge). Ends protectHyst points above (default 3). Default 10. If the device minSoc is higher, that one is used.</li>
<a id="ZendureCtl-attr-protectCharge"></a>
<li>protectCharge 0|1<br>Behaviour during battery protection. 1 (default): output limit 0 W, PV recharges the battery above the reserve. 0: output limited to the current PV power (PV goes to the house, the battery does not recover without sun surplus).</li>
<a id="ZendureCtl-attr-calibPause"></a>
<li>calibPause 0|1<br>1 (default): while the device reports socStatus calibrating, the module follows the calibration in two phases. Charge phase (SoC below calibTopSoc): output limit 0, optionally grid charging with calibAcW. Discharge phase (once calibTopSoc was reached): zero-export control without the module's own SoC limits, so the device can discharge into the house load. 0: normal control, SoC limits stay active.</li>
<a id="ZendureCtl-attr-calibTopSoc"></a>
<li>calibTopSoc &lt;Prozent&gt;<br>SoC at which the calibration counts as fully charged. Discharging is released only when additionally the charge power stayed at or below calibIdleW for calibIdleSec seconds. Default 100.</li>
<a id="ZendureCtl-attr-calibIdleW"></a>
<li>calibIdleW &lt;Watt&gt;<br>Charge power (outputPackPower) at or below which the battery counts as no longer charging. Default 10.</li>
<a id="ZendureCtl-attr-calibIdleSec"></a>
<li>calibIdleSec &lt;Sekunden&gt;<br>How long the battery must be full and no longer charging before discharging is released. Default 300.</li>
<a id="ZendureCtl-attr-fullChargeMonths"></a>
<li>fullChargeMonths &lt;Monate&gt;<br>Winter full charge: in these months (comma separated, default 11,12,1,2; empty = off) the battery is charged from the grid to 100 % once the last 100 % is older than fullChargeDays. Starts at fullChargeHour with input limit fullChargeW (output 0). Ends when the firmware reports the battery full (socLimit 1) or it is full and no longer charging (calibIdleW/calibIdleSec), when a device calibration starts, after fullChargeMaxH hours, or after 15 minutes without any grid input (device does not accept AC charging). At most one attempt per day.</li>
<a id="ZendureCtl-attr-fullChargeDays"></a>
<li>fullChargeDays &lt;Tage&gt;<br>Minimum days since the last 100 %. Default 14.</li>
<a id="ZendureCtl-attr-fullChargeHour"></a>
<li>fullChargeHour &lt;Stunde&gt;<br>Hour (0-23) in which the full charge may start. Default 1.</li>
<a id="ZendureCtl-attr-fullChargeW"></a>
<li>fullChargeW &lt;Watt&gt;<br>Input limit for the full charge. Default 800.</li>
<a id="ZendureCtl-attr-fullChargeMaxH"></a>
<li>fullChargeMaxH &lt;Stunden&gt;<br>Maximum duration, then the full charge is aborted. Default 8.</li>
<a id="ZendureCtl-attr-gridChargeSoc"></a>
<li>gridChargeSoc &lt;Prozent&gt;<br>Default target SoC for set gridCharge if no target is given. Default 100.</li>
<a id="ZendureCtl-attr-gridChargeMaxH"></a>
<li>gridChargeMaxH &lt;Stunden&gt;<br>Maximum duration of set gridCharge, then it is aborted (safety if it is never switched off). 0 = no limit. Default 8.</li>
<a id="ZendureCtl-attr-watchCalibH"></a>
<li>watchCalibH / watchHeatH / watchLowSocH &lt;Stunden&gt;<br>Watchdog: raises an alarm (readings alarm_watch_calib / alarm_watch_heat / alarm_watch_lowSoc) if the SoC calibration, battery heating or low SoC (protection active) lasts longer than this. It only notifies, it does not intervene. 0 = off. Defaults 48 / 24 / 24.</li>
<a id="ZendureCtl-attr-calibAcW"></a>
<li>calibAcW &lt;Watt&gt;<br>Only with calibPause 1. 0 (default): normal zero-export control without SoC limits during calibration. Greater than 0: during calibration the module switches to Input mode with this input limit (output limit 0), so the battery charges from the grid to 100 %. Afterwards it switches back to Output mode with input limit 0.</li>
<a id="ZendureCtl-attr-acHeat"></a>
<li>acHeat 0|1<br>1 (default): while the device reports battery heating (heatState) and PV is below acHeatPvW, the module switches the device to Input mode with input limit acHeatW, so it can heat from the grid. When heating ends or PV is sufficient, it switches back to Output mode with input limit 0.</li>
<a id="ZendureCtl-attr-acHeatW"></a>
<li>acHeatW &lt;Watt&gt;<br>Input limit used for AC heating. Default 100.</li>
<a id="ZendureCtl-attr-acHeatPvW"></a>
<li>acHeatPvW &lt;Watt&gt;<br>Below this PV power AC heating starts; it ends again at acHeatPvW + 50 W. Default 50.</li>
<a id="ZendureCtl-attr-minSocWinterMonths"></a>
<li>minSocWinterMonths &lt;Monate&gt; / minSocWinter / minSocSummer &lt;Prozent&gt;<br>Seasonal minSoc of the device. In the months of minSocWinterMonths (comma separated, e.g. 11,12,1,2; empty = off, default) the device minSoc is set to minSocWinter (default 50), in all other months to minSocSummer (default 10). Sent with the set command cmdMinSoc (default minSoc) of the MQTT2_DEVICE, only with control on and not during calibration. Changes are reported (event mode). The allowed range depends on the setList of the MQTT2_DEVICE.</li>
<a id="ZendureCtl-attr-acResendSec"></a>
<li>acResendSec &lt;Sekunden&gt;<br>With httpHost, switching to grid charging and back is sent as one combined HTTP command (smartMode, acMode, outputLimit, inputLimit) - the device does not accept the mode change from separate commands. If the device does not follow, the command is repeated after this many seconds. Default 60.</li>
<a id="ZendureCtl-attr-protectHyst"></a>
<li>protectHyst &lt;Prozent&gt;<br>Battery protection ends this many percentage points above reserveSoc/minSoc. Default 3. Smaller values end the protection earlier (e.g. 1 when the device recharges to minSoc itself).</li>
<a id="ZendureCtl-attr-socFullOn"></a>
<li>socFullOn &lt;Prozent&gt;<br>At this SoC the battery counts as full: the limit is raised to at least the current PV power. Default 99.</li>
<a id="ZendureCtl-attr-socFullOff"></a>
<li>socFullOff &lt;Prozent&gt;<br>Below this SoC the "full" state ends. Default 97.</li>
<a id="ZendureCtl-attr-meterStaleSec"></a>
<li>meterStaleSec &lt;Sekunden&gt;<br>If the Shelly value is older than this, the meter counts as failed: limit goes to staleSafeW and an alarm is raised. Default 30.</li>
<a id="ZendureCtl-attr-offlineSec"></a>
<li>offlineSec &lt;Sekunden&gt;<br>If the Zendure sends nothing for this long it counts as offline (alarm, no commands). Default 180.</li>
<a id="ZendureCtl-attr-staleSafeW"></a>
<li>staleSafeW &lt;Watt&gt;<br>Output limit used while the meter has failed. Default 0.</li>
<a id="ZendureCtl-attr-acStartW"></a>
<li>acStartW &lt;Watt&gt;<br>AC surplus charging: export to the grid above which charging may start. Default 300.</li>
<a id="ZendureCtl-attr-acStopW"></a>
<li>acStopW &lt;Watt&gt;<br>If the possible charge power stays below this for acDelay seconds, AC charging ends. Default 50.</li>
<a id="ZendureCtl-attr-acDelay"></a>
<li>acDelay &lt;Sekunden&gt;<br>Wait time before AC charging starts or ends. Default 120.</li>
<a id="ZendureCtl-attr-acBufferW"></a>
<li>acBufferW &lt;Watt&gt;<br>Safety margin: charging uses export minus this value. Default 30.</li>
<a id="ZendureCtl-attr-acModeCharge"></a>
<li>acModeCharge &lt;Text&gt;<br>Value of the acMode set command that enables AC charging. Use _ for spaces. Default Input_mode.</li>
<a id="ZendureCtl-attr-acModeDischarge"></a>
<li>acModeDischarge &lt;Text&gt;<br>Value of the acMode set command for normal operation. Default Output_mode.</li>
<a id="ZendureCtl-attr-cmdOut"></a>
<li>cmdOut &lt;Befehl&gt;<br>Name of the set command in the MQTT2_DEVICE for the output limit. Default outputLimit.</li>
<a id="ZendureCtl-attr-cmdIn"></a>
<li>cmdIn &lt;Befehl&gt;<br>Name of the set command for the input limit. Default inputLimit.</li>
<a id="ZendureCtl-attr-cmdAcMode"></a>
<li>cmdAcMode &lt;Befehl&gt;<br>Name of the set command for the AC mode. Default acMode.</li>
<a id="ZendureCtl-attr-initCmds"></a>
<li>initCmds &lt;Befehl Wert&gt;[,&lt;Befehl Wert&gt;...]<br>Commands sent once to the Zendure when control is switched to on. Example: smartMode ON. If the device value later differs (e.g. after a reboot) it is corrected automatically.</li>
<a id="ZendureCtl-attr-notifyCmd"></a>
<li>notifyCmd &lt;FHEM-Befehl&gt;<br>FHEM command used for notifications. $MSG is replaced by the text. Example: set Telegram message $MSG. Empty = log and reading lastEvent only.</li>
<a id="ZendureCtl-attr-notifyEvents"></a>
<li>notifyEvents &lt;Auswahl&gt;<br>Which events are reported: alarm, mode, control, ac, protect, full, heat, limit. Default: alarm,mode,control,ac,protect,full,heat.</li>
<a id="ZendureCtl-attr-notifyLimitInterval"></a>
<li>notifyLimitInterval &lt;Sekunden&gt;<br>Minimum seconds between two limit notifications (separately for output and input). Default 300.</li>
<a id="ZendureCtl-attr-httpHost"></a>
<li>httpHost &lt;IP&gt;<br>IP of the Zendure. Enables polling /properties/report (readings dev_*) and is required for set gridReverse/gridOffMode. Empty = off.</li>
<a id="ZendureCtl-attr-httpInterval"></a>
<li>httpInterval &lt;Sekunden&gt;<br>Seconds between HTTP polls. Minimum 10, default 60.</li>
<a id="ZendureCtl-attr-faultMinLevel"></a>
<li>faultMinLevel &lt;level&gt;<br>faultLevel (HTTP) from which a fault alarm (alarm_fault) is raised. Below that, is_error=1 or a faultLevel of at least warnMinLevel only raises a warning (alarm_warn). Default 2.</li>
<a id="ZendureCtl-attr-warnMinLevel"></a>
<li>warnMinLevel &lt;level&gt;<br>faultLevel (HTTP) from which a warning (alarm_warn) is raised, if it is below faultMinLevel. is_error=1 always raises a warning. Default 2: level 1, which the SF 2400 Pro reports every evening around dusk until the next morning, is ignored. 1 = warn on every faultLevel above 0 (behaviour up to version 1.9).</li>
<a id="ZendureCtl-attr-rdOut"></a>
<li>rdOut &lt;reading&gt;<br>Reading name for: output to home in W. Default outputHomePower.</li>
<a id="ZendureCtl-attr-rdPv"></a>
<li>rdPv &lt;reading&gt;<br>Reading name for: total PV power in W. Default solarInputPower.</li>
<a id="ZendureCtl-attr-rdSoc"></a>
<li>rdSoc &lt;reading&gt;<br>Reading name for: state of charge in percent. Default electricLevel.</li>
<a id="ZendureCtl-attr-rdSocSet"></a>
<li>rdSocSet &lt;reading&gt;<br>Reading name for: target SoC in percent. Default socSet.</li>
<a id="ZendureCtl-attr-rdOutLimit"></a>
<li>rdOutLimit &lt;reading&gt;<br>Reading name for: currently set output limit. Default outputLimit.</li>
<a id="ZendureCtl-attr-rdInLimit"></a>
<li>rdInLimit &lt;reading&gt;<br>Reading name for: currently set input limit. Default inputLimit.</li>
<a id="ZendureCtl-attr-rdAcIn"></a>
<li>rdAcIn &lt;reading&gt;<br>Reading name for: AC input power in W. Default gridInputPower.</li>
<a id="ZendureCtl-attr-rdAcMode"></a>
<li>rdAcMode &lt;reading&gt;<br>Reading name for: AC mode (text). Default acMode.</li>
<a id="ZendureCtl-attr-rdCharge"></a>
<li>rdCharge &lt;reading&gt;<br>Reading name for: battery charge power in W. Default outputPackPower.</li>
<a id="ZendureCtl-attr-rdDischarge"></a>
<li>rdDischarge &lt;reading&gt;<br>Reading name for: battery discharge power in W. Default packInputPower.</li>
<a id="ZendureCtl-attr-rdFault"></a>
<li>rdFault &lt;reading&gt;<br>Reading name for: fault level (if the device reports one). Default faultLevel.</li>
<a id="ZendureCtl-attr-rdAvail"></a>
<li>rdAvail &lt;reading&gt;<br>Reading name for: availability (online/offline). Default availability.</li>
<a id="ZendureCtl-attr-rdSocStatus"></a>
<li>rdSocStatus &lt;reading&gt;<br>Reading name for: SoC status (idle/calibrating). Default socStatus.</li>
<a id="ZendureCtl-attr-rdMeter"></a>
<li>rdMeter &lt;reading&gt;<br>Reading name for: total power at the Shelly over all phases, + import, - export (reading of the Shelly device). Default total_act_power.</li>
<a id="ZendureCtl-attr-rdInvMax"></a>
<li>rdInvMax &lt;reading&gt;<br>Reading name for: max. inverter power in W. Default inverseMaxPower.</li>
<a id="ZendureCtl-attr-rdMinSoc"></a>
<li>rdMinSoc &lt;reading&gt;<br>Reading name for: device minimum SoC in percent. Default minSoc.</li>
<a id="ZendureCtl-attr-rdPv1"></a>
<li>rdPv1 &lt;reading&gt;<br>Reading name for: PV input 1 in W (kWh counter kwhPv1). Default solarPower1.</li>
<a id="ZendureCtl-attr-rdPv2"></a>
<li>rdPv2 &lt;reading&gt;<br>Reading name for: PV input 2 in W (kwhPv2). Default solarPower2.</li>
<a id="ZendureCtl-attr-rdPv3"></a>
<li>rdPv3 &lt;reading&gt;<br>Reading name for: PV input 3 in W (kwhPv3). Default solarPower3.</li>
<a id="ZendureCtl-attr-rdPv4"></a>
<li>rdPv4 &lt;reading&gt;<br>Reading name for: PV input 4 in W (kwhPv4). Default solarPower4.</li>
</ul>
</ul>

=end html

=begin html_DE

<a id="ZendureCtl"></a>
<h3>ZendureCtl</h3>
<ul>
Regelung f&uuml;r den Zendure SolarFlow 2400 Pro: Nulleinspeisung nach einem Shelly-Z&auml;hler, drei Modi, Akku-Schutz, AC-&Uuml;berschussladen, kWh-Z&auml;hler, Alarme und Meldungen. Das Modul liest die Werte aus dem MQTT2_DEVICE des Zendure und sendet Befehle per <code>set &lt;MQTT2_DEVICE&gt; ...</code>. Das MQTT2_DEVICE braucht daf&uuml;r passende setList-Eintr&auml;ge (outputLimit, inputLimit, acMode ...).<br><br>
<a id="ZendureCtl-define"></a>
<b>Define</b>
<ul>
<code>define &lt;name&gt; ZendureCtl &lt;MQTT2_DEVICE&gt; &lt;Shelly-Device&gt;</code><br>
Beispiel: <code>define Zendure_Regler ZendureCtl MQTT2_Zendure MQTT2_ShellyPro3EM</code>
</ul><br>
<a id="ZendureCtl-set"></a>
<b>Set</b>
<ul>
<a id="ZendureCtl-set-mode"></a>
<li>mode Manuell|Nulleinspeisung|Laden_Fokus<br>Betriebsmodus. Manuell: feste Vorgabe aus manualW. Nulleinspeisung: dynamische Regelung nach dem Shelly. Laden_Fokus: Ausgang fest auf 0 W, der Akku wird bevorzugt geladen.</li>
<a id="ZendureCtl-set-manualW"></a>
<li>manualW &lt;Watt&gt;<br>Feste Watt-Vorgabe f&uuml;r den Modus Manuell (Slider, 0 bis maxOutW).</li>
<a id="ZendureCtl-set-acCharge"></a>
<li>acCharge on|off<br>Schaltet das automatische AC-&Uuml;berschussladen ein oder aus. Beim Ausschalten wird der Zendure wieder in den Normalmodus gesetzt und das Input-Limit auf 0.</li>
<a id="ZendureCtl-set-control"></a>
<li>control on|off<br>off = Testlauf: Das Modul rechnet und zeigt den Sollwert, sendet aber nichts. on = Befehle werden an den Zendure gesendet. Default off.</li>
<a id="ZendureCtl-set-acTest"></a>
<li>acTest &lt;Watt&gt;<br>Test des AC-Ladens: L&auml;dt 2 Minuten mit der angegebenen Leistung (Default 300 W) aus dem Netz und schaltet dann zur&uuml;ck. Das Ergebnis (h&ouml;chste Netzladeleistung) wird gemeldet. Nur mit control on.</li>
<a id="ZendureCtl-set-gridCharge"></a>
<li>gridCharge &lt;Watt&gt; [&lt;Ziel-SoC&gt;] | off<br>L&auml;dt den Akku mit der angegebenen Leistung aus dem Netz (50-2400 W, begrenzt durch maxInW), Output-Limit 0. Endet automatisch, wenn der Ziel-SoC erreicht ist (zweiter Parameter, sonst Attribut gridChargeSoc, Default 100; nie h&ouml;her als socSet des Ger&auml;ts), nach gridChargeMaxH Stunden, nach 15 Minuten ohne Netzbezug, wenn eine Kalibrierung des Ger&auml;ts beginnt, mit <code>gridCharge off</code> oder mit <code>control off</code>. Danach wird wieder auf Output mode mit Input-Limit 0 gestellt. Nur mit control on. Nicht dauerhaft: nach einem FHEM-Neustart ist das Netzladen aus. Start und Ende werden gemeldet (Event ac). Beispiel: <code>set Zendure_Regler gridCharge 800 80</code></li>
<a id="ZendureCtl-set-run"></a>
<li>run<br>F&uuml;hrt sofort einen Regelzyklus aus.</li>
<a id="ZendureCtl-set-gridReverse"></a>
<li>gridReverse 0|1|2<br>R&uuml;ckfluss-Einstellung des Ger&auml;ts, wird &uuml;ber die HTTP-Schnittstelle gesendet (httpHost n&ouml;tig). 1 = "Allow backflow" ist am SF 2400 Pro verifiziert. Die Bedeutung von 0 und 2 ist nicht dokumentiert: erst vorsichtig testen, den Klartext liefert das MQTT-Reading gridReverse; danach wieder auf den alten Wert stellen.</li>
<a id="ZendureCtl-set-gridOffMode"></a>
<li>gridOffMode Normal|Sparmodus|Aus<br>Off-Grid-Steckdose des Ger&auml;ts (App: Netzunabh&auml;ngiger Steckdosenschalter und Ausgangsbetriebsart), wird &uuml;ber die HTTP-Schnittstelle gesendet. Normal = 0 (Normaler Modus), Sparmodus = 1 (Economic), Aus = 2 (Schalter aus, im MQTT-Reading "OFF"). Alle drei Zuordnungen sind am Ger&auml;t best&auml;tigt (MQTT-Text: Normal mode, Economic mode, OFF).</li>
</ul><br>
<a id="ZendureCtl-readings"></a>
<b>Readings</b>
<ul>
<li>state: Kurztext mit Modus, Sollwert, Netzwert und SoC; "[Testlauf]" wenn control off ist</li>
<li>sollW: berechneter Sollwert des Output-Limits in W</li>
<li>lastSentW: zuletzt gesendetes Output-Limit in W</li>
<li>gridW: zuletzt gelesener Netzwert vom Shelly</li>
<li>acState: idle, charging (AC-&Uuml;berschussladen), test (acTest l&auml;uft), gridcharge (gridCharge l&auml;uft), fullcharge (Winter-Volladen), heat (AC-Heizen)</li>
<li>gridCharge: off oder die Ladeleistung in W, solange gridCharge l&auml;uft</li>
<li>protect / full: 1 wenn Akku-Schutz bzw. "Akku voll" aktiv ist</li>
<li>calibration: 1 solange das Ger&auml;t seine SoC-Kalibrierung macht (siehe calibPause)</li>
<li>acHeat: 1 solange das Modul den Zendure aus dem Netz heizen l&auml;sst (siehe Attribut acHeat)</li>
<li>fullCharge: 1 w&auml;hrend das Winter-Volladen l&auml;uft; lastFull: wann der SoC zuletzt 100 % erreicht hat</li>
<li>reason: Grund f&uuml;r den aktuellen Sollwert: full_charge (Winter-Volladen), zero_export (Nulleinspeisung), battery_full (Akku voll), protect_low_soc (Akku-Schutz), ac_charge (AC-Laden), ac_test (AC-Test), grid_charge (Netzladen), ac_heat (AC-Heizen), calib_charge / calib_discharge (Kalibrierung laden/entladen), meter_stale (Z&auml;hler veraltet), manual (Manuell), charge_focus (Laden_Fokus)</li>
<li>lastEvent: zuletzt gemeldetes Ereignis</li>
<li>alarm_offline / alarm_meter / alarm_fault / alarm_warn: 1 solange der jeweilige Alarm aktiv ist (alarm_warn: is_error, oder faultLevel ab warnMinLevel und unter faultMinLevel, z. B. K&auml;lteschutz)</li>
<li>kwhPv, kwhPv1-kwhPv4, kwhCharge, kwhDischarge, kwhOut, kwhAcIn: aufsummierte Energie in kWh (monoton steigend, f&uuml;r Tageswerte in DbLog/Grafana)</li>
<li>dev_*, httpState: zus&auml;tzliche Werte aus der HTTP-Schnittstelle (faultLevel, isError, rssi, gridState, acStatus, dcStatus, pvStatus, socLimit, fanMode, fanSpeed, batVoltV, gridReverse, gridOffMode, offGridState, acCouplingState, dryNodeState, phaseSwitch ...), Rohwerte des Ger&auml;ts</li>
<li>dev_packNTempC / dev_packNSoc: Temperatur in &deg;C und SoC je Akku-Pack, falls der Report packData enth&auml;lt</li>
<li>dev_hubTempC: Ger&auml;tetemperatur in &deg;C (hyperTmp); dev_heatState: 1 solange die Akku-Selbstheizung l&auml;uft</li>
</ul><br>
<a id="ZendureCtl-attr"></a>
<b>Attributes</b>
<ul>
<a id="ZendureCtl-attr-disable"></a>
<li>disable 0|1<br>Schaltet das Modul komplett ab: keine Berechnung, keine Befehle an den Zendure. Default 0.</li>
<a id="ZendureCtl-attr-interval"></a>
<li>interval &lt;Sekunden&gt;<br>Abstand zwischen zwei Regelzyklen. Kleiner = schnellere Reaktion. Minimum 2, Default 5.</li>
<a id="ZendureCtl-attr-targetGridW"></a>
<li>targetGridW &lt;Watt&gt;<br>Netzwert am Shelly, auf den geregelt wird. Positiv = leichter Netzbezug (Default 10, verhindert Einspeisung durch Messrauschen), 0 = exakt null, negativ = bewusste Einspeisung. Beispiel: -50 speist dauerhaft 50 W mehr ein, als im Haus verbraucht wird.</li>
<a id="ZendureCtl-attr-gain"></a>
<li>gain &lt;0.1-1&gt;<br>D&auml;mpfung der Nulleinspeisung: Anteil der Netzabweichung, der pro Regelzyklus korrigiert wird. 1 = volle Korrektur (schnell, kann aufschwingen), 0.5 = halbe Korrektur (ruhig). Default 0.5. Bei kleinem gain auch hystW klein halten (z. B. 10-15), sonst werden kleine Abweichungen nicht mehr ausgeregelt.</li>
<a id="ZendureCtl-attr-gainFast"></a>
<li>gainFast &lt;0.1-1&gt; / gainFastW &lt;Watt&gt;<br>Ist die Netzabweichung vom Ziel gr&ouml;&szlig;er als gainFastW (Default 100 W, z. B. Ofen aus), wird gainFast (Default 0.9) statt gain verwendet. Gro&szlig;e Lastspr&uuml;nge werden so schnell ausgeregelt, nahe am Ziel bleibt die Regelung ruhig.</li>
<a id="ZendureCtl-attr-settleSec"></a>
<li>settleSec &lt;Sekunden&gt; / followW &lt;Watt&gt;<br>Die Nulleinspeisung rechnet vom zuletzt gesendeten Output-Limit aus (die gemessene Abgabe kommt per MQTT versp&auml;tet). Nach einem gro&szlig;en Schritt (mehr als gainFastW) wartet sie settleSec Sekunden (Default 6), bis der Zendure nachgezogen hat, au&szlig;er die Netzabweichung kippt gro&szlig; in die Gegenrichtung (z. B. Ger&auml;t gleich wieder aus). Weicht die gemessene Abgabe danach noch um mehr als followW (Default 80 W) ab, z. B. an der Leistungsgrenze oder bei leerem Akku, wird die gemessene Abgabe als Basis genommen.</li>
<a id="ZendureCtl-attr-valueStaleSec"></a>
<li>valueStaleSec &lt;Sekunden&gt;<br>Wenn gr&ouml;&szlig;er 0: Die Readings f&uuml;r Abgabe und PV-Leistung gelten als ung&uuml;ltig, wenn sie &auml;lter sind. Dann sendet die Nulleinspeisung nichts. 0 = aus (Default). Nur sinnvoll, wenn das Ger&auml;t alle Werte regelm&auml;&szlig;ig sendet.</li>
<a id="ZendureCtl-attr-hystW"></a>
<li>hystW &lt;Watt&gt;<br>Hysterese: Ein neues Limit wird nur gesendet, wenn es um mehr als diesen Wert vom aktuellen abweicht (ein Limit von 0 wird immer gesendet). Spart Funkverkehr. Default 10.</li>
<a id="ZendureCtl-attr-maxOutW"></a>
<li>maxOutW &lt;Watt&gt;<br>Obergrenze f&uuml;r das Output-Limit. Default 2400. Zus&auml;tzlich begrenzt das Reading inverseMaxPower des Ger&auml;ts.</li>
<a id="ZendureCtl-attr-maxInW"></a>
<li>maxInW &lt;Watt&gt;<br>Obergrenze f&uuml;r das Input-Limit beim AC-Laden. Default 2400.</li>
<a id="ZendureCtl-attr-maxInterval"></a>
<li>maxInterval &lt;Sekunden&gt;<br>Nach sp&auml;testens dieser Zeit wird der Sollwert erneut gesendet, auch ohne &Auml;nderung (Selbstheilung nach Verbindungsabbruch). Default 60.</li>
<a id="ZendureCtl-attr-reserveSoc"></a>
<li>reserveSoc &lt;Prozent&gt;<br>Akku-Schutz: Bei diesem Ladestand oder darunter ist der Schutz aktiv (Verhalten siehe protectCharge). Der Schutz endet protectHyst Prozentpunkte dar&uuml;ber (Default 3). Default 10. Ist das minSoc im Ger&auml;t h&ouml;her, gilt dieses.</li>
<a id="ZendureCtl-attr-protectCharge"></a>
<li>protectCharge 0|1<br>Verhalten im Akku-Schutz. 1 (Default): Output-Limit 0 W, die PV l&auml;dt den Akku wieder &uuml;ber die Reserve (wichtig im Winter). 0: Abgabe h&ouml;chstens in H&ouml;he der aktuellen PV-Leistung; die PV geht dann ins Haus und der Akku erholt sich nicht.</li>
<a id="ZendureCtl-attr-calibPause"></a>
<li>calibPause 0|1<br>1 (Default): Solange das Ger&auml;t socStatus calibrating meldet, folgt das Modul der Kalibrierung in zwei Phasen. Ladephase (SoC unter calibTopSoc): Output-Limit 0, optional Laden aus dem Netz mit calibAcW. Entladephase (sobald calibTopSoc erreicht war): Nulleinspeisung ohne die eigenen SoC-Grenzen des Moduls, der Zendure kann also ins Haus entladen. Es wird nichts ins Netz eingespeist. Beginn, Phasenwechsel und Ende werden gemeldet (Event mode). 0: normale Regelung, SoC-Grenzen bleiben aktiv.</li>
<a id="ZendureCtl-attr-calibTopSoc"></a>
<li>calibTopSoc &lt;Prozent&gt;<br>Ladestand, ab dem die Kalibrierung als voll geladen gilt. Das Entladen wird erst freigegeben, wenn zus&auml;tzlich die Ladeleistung calibIdleSec Sekunden lang bei h&ouml;chstens calibIdleW lag (Zellausgleich vorbei). Default 100.</li>
<a id="ZendureCtl-attr-calibIdleW"></a>
<li>calibIdleW &lt;Watt&gt;<br>Ladeleistung (outputPackPower), bis zu der der Akku als &quot;l&auml;dt nicht mehr&quot; gilt. Default 10.</li>
<a id="ZendureCtl-attr-calibIdleSec"></a>
<li>calibIdleSec &lt;Sekunden&gt;<br>So lange muss der Akku voll sein und nicht mehr laden, bevor das Entladen freigegeben wird. Default 300.</li>
<a id="ZendureCtl-attr-fullChargeMonths"></a>
<li>fullChargeMonths &lt;Monate&gt;<br>Winter-Volladen: In diesen Monaten (mit Komma getrennt, Default 11,12,1,2; leer = aus) wird der Akku aus dem Netz auf 100 % geladen, wenn die letzten 100 % l&auml;nger als fullChargeDays her sind. Start zur Stunde fullChargeHour mit Input-Limit fullChargeW (Output 0). Ende, wenn die Firmware &quot;voll&quot; meldet (socLimit 1) oder der Akku voll ist und nicht mehr l&auml;dt (calibIdleW/calibIdleSec), wenn eine Kalibrierung des Ger&auml;ts beginnt, nach fullChargeMaxH Stunden oder nach 15 Minuten ohne Netzbezug (Ger&auml;t nimmt kein AC-Laden an). H&ouml;chstens ein Versuch pro Tag. Start und Ende werden gemeldet.</li>
<a id="ZendureCtl-attr-fullChargeDays"></a>
<li>fullChargeDays &lt;Tage&gt;<br>Mindestabstand zu den letzten 100 % in Tagen. Default 14.</li>
<a id="ZendureCtl-attr-fullChargeHour"></a>
<li>fullChargeHour &lt;Stunde&gt;<br>Stunde (0-23), in der das Volladen starten darf. Default 1.</li>
<a id="ZendureCtl-attr-fullChargeW"></a>
<li>fullChargeW &lt;Watt&gt;<br>Input-Limit f&uuml;r das Volladen. Default 800.</li>
<a id="ZendureCtl-attr-fullChargeMaxH"></a>
<li>fullChargeMaxH &lt;Stunden&gt;<br>H&ouml;chstdauer, danach wird abgebrochen. Default 8.</li>
<a id="ZendureCtl-attr-gridChargeSoc"></a>
<li>gridChargeSoc &lt;Prozent&gt;<br>Standard-Ziel-SoC f&uuml;r set gridCharge, wenn kein Ziel angegeben wird. Default 100.</li>
<a id="ZendureCtl-attr-gridChargeMaxH"></a>
<li>gridChargeMaxH &lt;Stunden&gt;<br>H&ouml;chstdauer f&uuml;r set gridCharge, danach wird abgebrochen (Sicherheit, falls es nie ausgeschaltet wird). 0 = unbegrenzt. Default 8.</li>
<a id="ZendureCtl-attr-watchCalibH"></a>
<li>watchCalibH / watchHeatH / watchLowSocH &lt;Stunden&gt;<br>W&auml;chter: meldet einen Alarm (Readings alarm_watch_calib / alarm_watch_heat / alarm_watch_lowSoc), wenn die SoC-Kalibrierung, die Akku-Heizung oder ein SoC unter der Reserve (Akku-Schutz) l&auml;nger dauert. Er meldet nur und greift nicht ein. 0 = aus. Default 48 / 24 / 24 Stunden.</li>
<a id="ZendureCtl-attr-calibAcW"></a>
<li>calibAcW &lt;Watt&gt;<br>Nur mit calibPause 1. 0 (Default): W&auml;hrend der Kalibrierung normale Nulleinspeisung ohne SoC-Grenzen. Gr&ouml;&szlig;er 0: W&auml;hrend der Kalibrierung schaltet das Modul auf Input mode mit diesem Input-Limit (Output-Limit 0). Der Akku l&auml;dt dann aus dem Netz bis 100 %. Danach wird wieder auf Output mode mit Input-Limit 0 gestellt.</li>
<a id="ZendureCtl-attr-acHeat"></a>
<li>acHeat 0|1<br>1 (Default): Meldet der Zendure Akku-Heizung (heatState) und die PV-Leistung liegt unter acHeatPvW, schaltet das Modul auf Input mode mit Input-Limit acHeatW. Der Zendure kann dann aus dem Netz heizen statt zu warten. Ist die Heizung aus oder reicht die PV, wird wieder auf Output mode mit Input-Limit 0 gestellt. Start und Ende werden gemeldet (Event heat).</li>
<a id="ZendureCtl-attr-acHeatW"></a>
<li>acHeatW &lt;Watt&gt;<br>Input-Limit f&uuml;r das AC-Heizen. Default 100.</li>
<a id="ZendureCtl-attr-acHeatPvW"></a>
<li>acHeatPvW &lt;Watt&gt;<br>Unter dieser PV-Leistung startet das AC-Heizen, ab acHeatPvW + 50 W endet es wieder. Default 50.</li>
<a id="ZendureCtl-attr-minSocWinterMonths"></a>
<li>minSocWinterMonths &lt;Monate&gt; / minSocWinter / minSocSummer &lt;Prozent&gt;<br>minSoc des Ger&auml;ts je nach Jahreszeit. In den Monaten aus minSocWinterMonths (mit Komma getrennt, z. B. 11,12,1,2; leer = aus, Default) wird der minSoc des Zendure auf minSocWinter gesetzt (Default 50), in allen anderen Monaten auf minSocSummer (Default 10). Gesendet wird mit dem set-Befehl cmdMinSoc (Default minSoc) des MQTT2_DEVICE, nur bei control on und nicht w&auml;hrend einer Kalibrierung. &Auml;nderungen werden gemeldet (Event mode). Der erlaubte Bereich h&auml;ngt von der setList des MQTT2_DEVICE ab. Wird minSoc in der App oder von HEMS ge&auml;ndert, stellt das Modul ihn wieder auf den Saisonwert zur&uuml;ck.</li>
<a id="ZendureCtl-attr-acResendSec"></a>
<li>acResendSec &lt;Sekunden&gt;<br>Mit httpHost wird das Umschalten auf Laden aus dem Netz und zur&uuml;ck als EIN gemeinsamer HTTP-Befehl gesendet (smartMode, acMode, outputLimit, inputLimit). Aus einzelnen Befehlen &uuml;bernimmt der Zendure den Moduswechsel nicht. Folgt das Ger&auml;t nicht, wird der Befehl nach dieser Zeit wiederholt. Default 60.</li>
<a id="ZendureCtl-attr-protectHyst"></a>
<li>protectHyst &lt;Prozent&gt;<br>Der Akku-Schutz endet so viele Prozentpunkte &uuml;ber reserveSoc bzw. minSoc. Default 3. Kleinere Werte beenden den Schutz fr&uuml;her, z. B. 1, wenn der Zendure selbst bis minSoc nachl&auml;dt.</li>
<a id="ZendureCtl-attr-socFullOn"></a>
<li>socFullOn &lt;Prozent&gt;<br>Ab diesem Ladestand gilt der Akku als voll: Das Limit wird mindestens auf die aktuelle PV-Leistung gesetzt, damit kein Solarstrom verloren geht. Default 99.</li>
<a id="ZendureCtl-attr-socFullOff"></a>
<li>socFullOff &lt;Prozent&gt;<br>Unter diesem Ladestand endet der Zustand "voll". Default 97.</li>
<a id="ZendureCtl-attr-meterStaleSec"></a>
<li>meterStaleSec &lt;Sekunden&gt;<br>Ist der Shelly-Wert &auml;lter als dieser Wert, gilt der Z&auml;hler als ausgefallen: Das Limit wird auf staleSafeW gesetzt und ein Alarm gemeldet. Default 30.</li>
<a id="ZendureCtl-attr-offlineSec"></a>
<li>offlineSec &lt;Sekunden&gt;<br>Sendet der Zendure so lange nichts, gilt er als offline (Alarm, keine Befehle). Auch das Reading availability mit dem Wert offline l&ouml;st das aus. Default 180.</li>
<a id="ZendureCtl-attr-staleSafeW"></a>
<li>staleSafeW &lt;Watt&gt;<br>Output-Limit, das bei ausgefallenem Z&auml;hler gesetzt wird. Default 0.</li>
<a id="ZendureCtl-attr-acStartW"></a>
<li>acStartW &lt;Watt&gt;<br>AC-&Uuml;berschussladen: Einspeisung ins Netz (z. B. durch eine andere PV-Anlage), ab der das Laden starten darf. Default 300.</li>
<a id="ZendureCtl-attr-acStopW"></a>
<li>acStopW &lt;Watt&gt;<br>F&auml;llt die m&ouml;gliche Ladeleistung f&uuml;r acDelay Sekunden unter diesen Wert, endet das AC-Laden. Default 50.</li>
<a id="ZendureCtl-attr-acDelay"></a>
<li>acDelay &lt;Sekunden&gt;<br>Wartezeit, bevor AC-Laden startet bzw. endet, damit kurze Wolken oder Lastspitzen nicht schalten. Default 120.</li>
<a id="ZendureCtl-attr-acBufferW"></a>
<li>acBufferW &lt;Watt&gt;<br>Sicherheitsabstand: Es wird nur mit der Einspeisung minus diesem Wert geladen. Default 30.</li>
<a id="ZendureCtl-attr-acModeCharge"></a>
<li>acModeCharge &lt;Text&gt;<br>Wert f&uuml;r den set-Befehl acMode, der AC-Laden einschaltet. Leerzeichen als _ schreiben. Default Input_mode (Ger&auml;tewert "Input mode").</li>
<a id="ZendureCtl-attr-acModeDischarge"></a>
<li>acModeDischarge &lt;Text&gt;<br>Wert f&uuml;r den set-Befehl acMode im Normalbetrieb (Entladen/Ausgabe). Default Output_mode (Ger&auml;tewert "Output mode").</li>
<a id="ZendureCtl-attr-cmdOut"></a>
<li>cmdOut &lt;Befehl&gt;<br>Name des set-Befehls im MQTT2_DEVICE f&uuml;r das Output-Limit. Default outputLimit.</li>
<a id="ZendureCtl-attr-cmdIn"></a>
<li>cmdIn &lt;Befehl&gt;<br>Name des set-Befehls im MQTT2_DEVICE f&uuml;r das Input-Limit. Default inputLimit.</li>
<a id="ZendureCtl-attr-cmdAcMode"></a>
<li>cmdAcMode &lt;Befehl&gt;<br>Name des set-Befehls im MQTT2_DEVICE f&uuml;r den AC-Modus. Default acMode.</li>
<a id="ZendureCtl-attr-initCmds"></a>
<li>initCmds &lt;Befehl Wert&gt;[,&lt;Befehl Wert&gt;...]<br>Befehle, die einmalig an den Zendure gesendet werden, sobald control auf on geschaltet wird. Beispiel: smartMode ON (Parameter werden nicht ins Flash geschrieben, wichtig bei h&auml;ufigen Limit-&Auml;nderungen). Weicht der Wert im Ger&auml;t sp&auml;ter ab (z. B. nach einem Neustart), wird er automatisch korrigiert.</li>
<a id="ZendureCtl-attr-notifyCmd"></a>
<li>notifyCmd &lt;FHEM-Befehl&gt;<br>FHEM-Befehl f&uuml;r Meldungen. $MSG wird durch den Text ersetzt. Beispiel: set Telegram message $MSG. Leer = nur Log-Eintrag und Reading lastEvent.</li>
<a id="ZendureCtl-attr-notifyEvents"></a>
<li>notifyEvents &lt;Auswahl&gt;<br>Welche Ereignisse gemeldet werden: alarm (Zendure offline, Z&auml;hler ausgefallen, Fehler), mode (Modus oder manuelle Vorgabe ge&auml;ndert), control (Regelung ein/aus, Init-Befehle), ac (AC-Laden gestartet/beendet, acCharge ge&auml;ndert), protect (Akku-Schutz an/aus), full (Akku voll an/aus), heat (Akku-Heizung an/aus), limit (gesendete Limit-&Auml;nderungen, gedrosselt durch notifyLimitInterval). Default: alarm,mode,control,ac,protect,full,heat.</li>
<a id="ZendureCtl-attr-notifyLimitInterval"></a>
<li>notifyLimitInterval &lt;Sekunden&gt;<br>Mindestabstand zwischen zwei limit-Meldungen, getrennt f&uuml;r Output- und Input-Limit. Default 300.</li>
<a id="ZendureCtl-attr-httpHost"></a>
<li>httpHost &lt;IP&gt;<br>IP-Adresse des Zendure. Aktiviert das regelm&auml;&szlig;ige Lesen von /properties/report. Daraus kommen die Readings dev_* (faultLevel, is_error, rssi, Fan, gridState, acStatus ...), die per MQTT fehlen. Au&szlig;erdem n&ouml;tig f&uuml;r set gridReverse und gridOffMode. Leer = aus.</li>
<a id="ZendureCtl-attr-httpInterval"></a>
<li>httpInterval &lt;Sekunden&gt;<br>Abstand der HTTP-Abfragen. Minimum 10, Default 60.</li>
<a id="ZendureCtl-attr-faultMinLevel"></a>
<li>faultMinLevel &lt;Stufe&gt;<br>Ab dieser faultLevel-Stufe (HTTP) wird ein Fehler-Alarm (alarm_fault) gemeldet. Darunter l&ouml;sen is_error=1 oder ein faultLevel ab warnMinLevel nur eine Warnung (alarm_warn) aus, z. B. beim K&auml;lteschutz (Fehlercode 227). Default 2.</li>
<a id="ZendureCtl-attr-warnMinLevel"></a>
<li>warnMinLevel &lt;Stufe&gt;<br>Ab dieser faultLevel-Stufe (HTTP) wird eine Warnung (alarm_warn) gemeldet, sofern sie unter faultMinLevel liegt. is_error=1 meldet immer eine Warnung. Default 2: Stufe 1, die der SF 2400 Pro jeden Abend ab der D&auml;mmerung bis zum n&auml;chsten Morgen meldet, wird ignoriert. 1 = Warnung bei jedem faultLevel &uuml;ber 0 (Verhalten bis Version 1.9).</li>
<a id="ZendureCtl-attr-rdOut"></a>
<li>rdOut &lt;reading&gt;<br>Name des Readings f&uuml;r: Abgabe ans Haus in W. Default outputHomePower.</li>
<a id="ZendureCtl-attr-rdPv"></a>
<li>rdPv &lt;reading&gt;<br>Name des Readings f&uuml;r: PV-Gesamtleistung in W. Default solarInputPower.</li>
<a id="ZendureCtl-attr-rdSoc"></a>
<li>rdSoc &lt;reading&gt;<br>Name des Readings f&uuml;r: Ladestand in Prozent. Default electricLevel.</li>
<a id="ZendureCtl-attr-rdSocSet"></a>
<li>rdSocSet &lt;reading&gt;<br>Name des Readings f&uuml;r: Ziel-Ladestand in Prozent. Default socSet.</li>
<a id="ZendureCtl-attr-rdOutLimit"></a>
<li>rdOutLimit &lt;reading&gt;<br>Name des Readings f&uuml;r: aktuell gesetztes Output-Limit. Default outputLimit.</li>
<a id="ZendureCtl-attr-rdInLimit"></a>
<li>rdInLimit &lt;reading&gt;<br>Name des Readings f&uuml;r: aktuell gesetztes Input-Limit. Default inputLimit.</li>
<a id="ZendureCtl-attr-rdAcIn"></a>
<li>rdAcIn &lt;reading&gt;<br>Name des Readings f&uuml;r: AC-Eingangsleistung in W. Default gridInputPower.</li>
<a id="ZendureCtl-attr-rdAcMode"></a>
<li>rdAcMode &lt;reading&gt;<br>Name des Readings f&uuml;r: AC-Modus (Text). Default acMode.</li>
<a id="ZendureCtl-attr-rdCharge"></a>
<li>rdCharge &lt;reading&gt;<br>Name des Readings f&uuml;r: Akku-Ladeleistung in W. Default outputPackPower.</li>
<a id="ZendureCtl-attr-rdDischarge"></a>
<li>rdDischarge &lt;reading&gt;<br>Name des Readings f&uuml;r: Akku-Entladeleistung in W. Default packInputPower.</li>
<a id="ZendureCtl-attr-rdFault"></a>
<li>rdFault &lt;reading&gt;<br>Name des Readings f&uuml;r: Fehlerstufe (falls das Ger&auml;t eine meldet). Default faultLevel.</li>
<a id="ZendureCtl-attr-rdAvail"></a>
<li>rdAvail &lt;reading&gt;<br>Name des Readings f&uuml;r: Verf&uuml;gbarkeit (online/offline). Default availability.</li>
<a id="ZendureCtl-attr-rdSocStatus"></a>
<li>rdSocStatus &lt;reading&gt;<br>Name des Readings f&uuml;r: SoC-Status (idle/calibrating). Default socStatus.</li>
<a id="ZendureCtl-attr-rdMeter"></a>
<li>rdMeter &lt;reading&gt;<br>Name des Readings f&uuml;r: Gesamtleistung am Shelly &uuml;ber alle Phasen, + Bezug, - Einspeisung (Reading am Shelly-Device). Default total_act_power.</li>
<a id="ZendureCtl-attr-rdInvMax"></a>
<li>rdInvMax &lt;reading&gt;<br>Name des Readings f&uuml;r: max. Wechselrichterleistung in W. Default inverseMaxPower.</li>
<a id="ZendureCtl-attr-rdMinSoc"></a>
<li>rdMinSoc &lt;reading&gt;<br>Name des Readings f&uuml;r: Min-SoC im Ger&auml;t in Prozent. Default minSoc.</li>
<a id="ZendureCtl-attr-rdPv1"></a>
<li>rdPv1 &lt;reading&gt;<br>Name des Readings f&uuml;r: PV-Eingang 1 in W (kWh-Z&auml;hler kwhPv1). Default solarPower1.</li>
<a id="ZendureCtl-attr-rdPv2"></a>
<li>rdPv2 &lt;reading&gt;<br>Name des Readings f&uuml;r: PV-Eingang 2 in W (kwhPv2). Default solarPower2.</li>
<a id="ZendureCtl-attr-rdPv3"></a>
<li>rdPv3 &lt;reading&gt;<br>Name des Readings f&uuml;r: PV-Eingang 3 in W (kwhPv3). Default solarPower3.</li>
<a id="ZendureCtl-attr-rdPv4"></a>
<li>rdPv4 &lt;reading&gt;<br>Name des Readings f&uuml;r: PV-Eingang 4 in W (kwhPv4). Default solarPower4.</li>
</ul>
</ul>

=end html_DE
=cut
