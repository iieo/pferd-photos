# Sichern, ohne die App zu öffnen

Stand 30.12.2026, geprüft mit dem SDK von Xcode 27.3. „Doku“ heißt: Der Hersteller schreibt es so. „Erfahrung“ heißt: Berichte anderer Entwickler, nicht vom Hersteller bestätigt. „Offen“ heißt: Das zeigt nur ein echtes Gerät.

## Kurz gesagt

- **iPhone:** Eine Garantie gibt es nicht, Apple entscheidet über jeden Start. Am weitesten kommt man mit vielen kleinen Gelegenheiten, die jede Sekunde nutzen. Das ist jetzt eingebaut. Dazu kommen zwei Wege, die der Nutzer selbst anstößt: „Beim Verlassen weiter sichern“ und eine Automation beim Laden.
- **Apples Foto-Upload-Extension** schickt Fotos unverschlüsselt und scheidet als Upload aus. Als reiner Wecker ist sie denkbar, aber nicht belegt. Siehe „Entscheidung“.
- **Android:** Dort geht deutlich mehr. Das System meldet neue Fotos selbst, auch wenn die App zu ist. Gebaut ist noch nichts.

## iPhone

| Weg | Ohne Öffnen? | Wie schnell etwa | Grenzen | Stand |
|---|---|---|---|---|
| Verschlüsselte Teile an Background-URLSession | ja, für Fotos, die schon verschlüsselt sind | Minuten bis Stunden | Beim Verlassen übergebene Teile gelten als „nach Ermessen“: iOS wartet gern auf Strom und WLAN ([Doku][disc]). Jeder Neustart durch die Session verlängert die nächste Pause ([Doku][bgdl], [Forum][rate]). Wegwischen bricht alles ab ([Doku][bg]) | verbessert |
| BGAppRefreshTask | ja | meist einige Male am Tag, je nach Nutzung (Erfahrung) | bis 30 Sekunden ([Doku][strat]), nicht bei ausgeschalteter Hintergrundaktualisierung | verbessert |
| BGProcessingTask | ja | oft nachts am Strom | Minuten, nur wenn das iPhone unbenutzt ist. Der Header nennt zwei Tage als Ziel, sofern die App in der letzten Woche benutzt wurde | verbessert, dazu ein zweiter ohne Strom |
| BGContinuedProcessingTask, ab iOS 26 | nein, startet mit einem Tipp | volle Geschwindigkeit, auch nach dem Verlassen | Fortschritt muss laufen, sonst beendet iOS sie. Wegwischen beendet sie ([Doku][cont]) | gebaut |
| Kurzbefehle-Automation „Ladegerät“ | ja, einmal einrichten | sobald man lädt | bis 30 Sekunden, ab iOS 27 länger ([Doku][long]). Nach Wegwischen: offen | gebaut |
| Foto-Upload-Extension, ab iOS 26.1 | ja | 1 Minute bis Stunden (Erfahrung) | sendet Klartext, siehe unten | als Upload abgelehnt |
| Stiller Push | ja | Minuten | höchstens etwa drei pro Stunde, keine Zusage ([Doku][strat]). Braucht Apples Push-Dienst und damit für jeden selbst betriebenen Server einen zentralen Absender. Der Server weiß außerdem nichts von neuen Fotos | nicht empfohlen |
| Standortänderung | ja | bei Ortswechsel | Dauerzugriff auf den Standort nur als Wecker. Das verstößt gegen „nur für den vorgesehenen Zweck“ ([Regel 2.5.4 und 5.1.5][review]) und passt nicht zu dieser App | abgelehnt |

### Was die Foto-Upload-Extension wirklich tut

- Die App erlaubt sie mit `setUploadJobExtensionEnabled`. Danach ruft iOS `process()` auf (ab iOS 27 `processJobs()`), wenn es neue Fotos gibt und Netz, Strom und Nutzung passen ([Doku][ext]). Nötig sind Zugriff auf alle Fotos und `com.apple.photos.background-upload` in der Info.plist, ein besonderes Entitlement nennt die Doku nicht.
- **Ein Auftrag besteht nur aus Ziel und Foto-Ressource.** Es gibt keine Stelle, an der man verschlüsseln könnte. Das bestätigen Header, ein Apple-Ingenieur im [Forum][chunk] (eine ganze Ressource, eine Anfrage, keine Stücke) und ein offener Wunsch eines anderen Anbieters mit Ende-zu-Ende-Verschlüsselung ([FB23870865][radar], hier nur als Suchauszug gelesen). Für uns ausgeschlossen, auch nicht über einen lokalen Server.
- **Download-Aufträge (26.4)** holen Originale aus iCloud, ohne sie zu senden. Sie sind nützlich, aber an dieselbe Extension gebunden. iOS darf das Geladene jederzeit wieder löschen.
- **`BackgroundUploadURLBase`** ist Pflicht und steht fest in der App („für die Prüfung des Netzwerkzugriffs“). Bei selbst betriebenen Servern kennen wir die Adresse beim Bauen nicht. Ob iOS andere Adressen sperrt: offen.
- **Nicht dokumentiert:** Speichergrenze (nur „wenig benutzen“), Laufzeit je Aufruf, Verhalten nach Wegwischen, nach Neustart und bei ausgeschalteter Hintergrundaktualisierung. Entwickler melden ausbleibende Aufrufe ([Forum][nocall], [Forum][262]).

### Schlüssel und gesperrtes iPhone

- Hauptschlüssel und Token liegen als `AfterFirstUnlockThisDeviceOnly` im privaten Schlüsselbund der App, die Dateien als `CompleteUntilFirstUserAuthentication`. Das ist nötig, damit überhaupt etwas bei gesperrtem Gerät läuft. Die Folge: Vom ersten Entsperren bis zum Ausschalten sind die Schlüssel für die laufende App lesbar. Wer ein eingeschaltetes, gesperrtes iPhone mit Spezialwerkzeug öffnet, kommt eher daran als bei einem ausgeschalteten.
- Nach einem Neustart läuft bis zum ersten Entsperren nichts. Das bleibt so.
- Eine Extension, die selbst verschlüsselt, ist ein eigener Prozess. Sie bräuchte Schlüssel in einer gemeinsamen Gruppe, die Datenbank in der App Group und eine Sperre gegen doppelte Arbeit. Wird sie angehalten, während sie die Datenbank sperrt, beendet iOS sie mit [0xdead10cc][dead].

### Entscheidung: die Extension als Wecker

**Gebaut ist davon nichts.** Zwei Varianten:

1. **Klingel, ohne Schlüssel (nur als Versuch sinnvoll).** Die Extension legt keinen Auftrag an, liest kein Foto und kennt keinen Schlüssel. Sie stellt nur eine winzige Anfrage ohne Token in eine eigene Background-URLSession. Ist die fertig und die Extension beendet, startet iOS laut [Extension-Leitfaden][extguide] die **App** im Hintergrund. Dort läuft der vorhandene Weg, etwa 20 Sekunden je Klingeln. Datenbank und Schlüssel bleiben, wo sie sind, ein Umzug entfällt.
   - Risiken: Apple verlangt Schnittstellen „für ihren vorgesehenen Zweck“ ([Regel 2.5.1][review]), eine Extension ohne Aufträge kann in der Prüfung scheitern. Ohne Aufträge könnte iOS sie seltener rufen. Die feste Adresse kann sie bei eigenen Servern blockieren. Der Leitfaden ist älter als diese Extension.
   - Aufwand: klein, aber nur mit iPhone und bezahltem Entwicklerkonto zu beurteilen.
2. **Extension verschlüsselt selbst (nicht empfohlen).** Umzug bestehender Installationen: neue Version legt eine Kopie des Schlüssels in die Gruppe und verschiebt die Datenbank bei geschlossener Sitzung in die App Group, prüft sie, löscht erst dann das Alte und kann bei Abbruch neu beginnen. Danach braucht jede Schreibstelle eine Prozess-Sperre und `beginActivity`.
   - Risiken: doppelter Angriffsraum für den Hauptschlüssel, Datenbankschaden oder Kontoverlust auf dem Gerät bei einem Fehler im Umzug, Abbruch durch 0xdead10cc, unbekannte Speichergrenze. Besser wäre dann ein eigener Schlüssel, der nur verschlüsseln kann. Das ändert das Krypto-Format.

**Entschieden am 30.12.2026:** Zuerst wird auf einem echten iPhone gemessen, was die eingebauten Wege bringen. Bis dahin wird kein Wecker gebaut. Reicht es nicht, kommt Variante 1 als Versuch infrage. Von Variante 2 raten wir ab.

### Was jetzt eingebaut ist

- **Beim Verlassen:** Ist wenig offen, sendet die App bis zu 11 Sekunden selbst weiter. Sonst hört sie sofort auf, auch mitten in einem Teil, und übergibt verschlüsselte Teile in wachsenden Portionen. Vorher wartete sie auf laufende Teile von bis zu 32 MB. Auf langsamer Leitung verging damit die ganze Zeit, und es wurde nichts übergeben.
- **Vorrat:** bis 100 Dateien und 1 GB, wenn mehr als 6 GB frei sind. Sonst 40 Dateien und 400 MB wie bisher.
- **Kette:** Weckt eine fertige Übertragung die App, sucht sie jetzt auch neue Fotos und füllt den Vorrat auf. Vorher endete die Kette, wenn der Vorrat leer war.
- **Planung:** kurze Starts frühestens nach 15 Minuten statt einer Stunde, mit eigener Frist statt Abbruch durch iOS. Dazu ein langer Start auch ohne Strom.
- **„Beim Verlassen weiter sichern“** ab iOS 26 und 20 fehlenden Fotos, im Menü. Auf iOS 18 erscheint der Knopf nicht.
- **„Fotos sichern“** für Kurzbefehle. Läuft auch gesperrt und nennt nur Zahlen.
- **Anzeige** unter „Sicherung“: wann zuletzt bei geschlossener App gesichert wurde und was gerade bremst.

Unverändert: Verschlüsselung, Server und die Regel, dass nur vom Server bestätigte Fotos als gesichert gelten.

## Android (Entwurf)

| Weg | Ohne Öffnen? | Wie schnell etwa | Grenzen | Aufwand |
|---|---|---|---|---|
| WorkManager mit Content-URI-Auslöser auf MediaStore | ja | Sekunden bis Minuten, in Doze später | gilt einmal, also nach jedem Lauf neu anmelden. Mit Neustart-Schutz nur auf neuen Versionen kombinierbar ([Doku][jobinfo]) | klein |
| WorkManager alle paar Stunden, WLAN | ja | nach Nutzung: von 10 Minuten je 4 Stunden bis 10 Minuten am Tag, am Strom fast unbegrenzt ([Doku][power]) | selten benutzte Apps bekommen kaum Netz, nach 8 Tagen ohne Benutzung nur ein Lauf am Tag ([Doku][bucket]) | klein |
| User-Initiated Data Transfer, ab Android 14 | nein, Start bei offener App | sofort, lange | Benachrichtigung ist Pflicht, zählt nicht gegen die Grenzen ([Doku][uidt]) | mittel |
| Foreground Service `dataSync` | bedingt | sofort | ab Android 15 zusammen 6 Stunden am Tag ([Doku][fgs]). Google rät davon ab. `mediaProcessing` ist zum Umrechnen gedacht, nicht zum Senden | mittel, nur vor Android 14 |
| Ausnahme vom Akkusparen | verstärkt die anderen | | Play erlaubt die direkte Frage nur in engen Fällen, Fotosicherung steht nicht in der Liste ([Doku][doze]). Erlaubt ist, die Systemseite zu öffnen | klein |

**Empfehlung:** Auslöser für neue Fotos, dazu ein regelmäßiger Lauf als Netz und User-Initiated Data Transfer für die erste große Sicherung. Vor Android 14 dafür ein `dataSync`-Dienst.

- Wegwischen beendet auf normalem Android die Arbeit nicht. „Beenden erzwingen“ schon, bis man die App öffnet. Huawei, Xiaomi, OnePlus und Samsung beenden Apps strenger ([Erfahrung][kill]). Dort braucht es einen Hinweis mit dem passenden Weg in die Einstellungen.
- „Nur ausgewählte Fotos“ heißt: Neue Fotos sieht die App nicht, und der Zugriff läuft ab ([Doku][partial]). Das muss die App sagen. Für den vollen Zugriff verlangt Play eine Begründung, eine Fotos-App erfüllt sie nach dem [Wortlaut][play].
- Ein Widget auf dem Startbildschirm schützt vor der strengsten Stufe ([Doku][bucket]).

## Was man Nutzern versprechen darf

- „Neue Fotos sichert die App meist von selbst, am ehesten am Strom und im WLAN. Das kann einen Tag oder länger dauern.“
- „Für die erste große Sicherung lass die App offen oder tippe auf ‚Beim Verlassen weiter sichern‘.“
- iPhone: „Wische die App nicht weg. Sonst pausiert die Sicherung, bis du sie wieder öffnest.“
- „Im Stromsparmodus, ohne WLAN und nach einem Neustart bis zum ersten Entsperren pausiert die Sicherung.“
- Nicht versprechen: „sofort“, „immer“, eine Uhrzeit.

## Prüfliste für ein echtes iPhone

Vorher: App aus Xcode starten, Sicherung einrichten, Zugriff auf alle Fotos. Danach in Xcode auf „Stop“ und die App vom Home-Bildschirm neu öffnen, sonst verfälscht Xcode die Hintergrundzeiten. Ergebnis jeweils unter Menü, „Sicherung“, „Bei geschlossener App“ ablesen.

1. **Kurz verlassen:** 3 Fotos machen, App öffnen, nach 2 Sekunden zum Home-Bildschirm. Nach 1 Minute auf einem zweiten Gerät oder im Web nachsehen. Erwartet: alle da.
2. **Vorrat:** 200 Fotos fehlen, App 1 Minute offen, dann verlassen. iPhone ans Ladegerät, WLAN an, 1 Stunde liegen lassen. Erwartet: Zahl unter „Zuletzt“ steigt, ohne dass die App offen war.
3. **Weiter sichern:** Menü, „Beim Verlassen weiter sichern“, App verlassen, iPhone sperren. Erwartet: Fortschritt auf dem Sperrbildschirm läuft 10 Minuten weiter. Danach einmal mit einem Video über 1 GB, einmal dort abbrechen, einmal WLAN aus.
4. **Nacht:** 10 Fotos machen, App **nicht** öffnen, nachts laden. Morgens „Zuletzt“ ansehen, bevor du etwas anderes tust.
5. **Automation:** Kurzbefehle, Automation, „+“, „Ladegerät“, „Ist verbunden“, „Sofort ausführen“, Aktion „Fotos sichern“. 5 Fotos machen, sperren, Ladegerät anstecken. Danach dasselbe, nachdem die App weggewischt wurde.
6. **Wegwischen:** mitten in der Sicherung wegwischen, 1 Stunde warten, öffnen. Erwartet: Es geht weiter, nichts ist doppelt, nichts Fehlendes gilt als gesichert.
7. **Neustart:** iPhone neu starten, 10 Minuten gesperrt am Strom lassen, dann entsperren und liegen lassen.
8. **Bremsen:** Hintergrundaktualisierung aus, Stromsparmodus an, WLAN aus, „Ausgewählte Fotos“. Jede Zeile muss erscheinen und wieder verschwinden, „Einstellungen öffnen“ muss zur App führen.
9. **iOS gezielt starten:** mit Xcode verbunden, App verlassen, Pause drücken und in der Konsole eingeben: `e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"app.pferdphotos.ios.refresh"]`, dann weiterlaufen lassen. Ebenso mit `.backup` und `.catchup`.

[disc]: https://developer.apple.com/documentation/foundation/urlsessionconfiguration/isdiscretionary
[bgdl]: https://developer.apple.com/documentation/foundation/downloading-files-in-the-background
[rate]: https://developer.apple.com/forums/thread/14854
[bg]: https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)
[strat]: https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app
[cont]: https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados
[long]: https://developer.apple.com/documentation/appintents/longrunningintent
[review]: https://developer.apple.com/app-store/review/guidelines/
[ext]: https://developer.apple.com/documentation/photokit/uploading-asset-resources-in-the-background
[chunk]: https://developer.apple.com/forums/thread/818566
[radar]: https://openradar.appspot.com/FB23870865
[nocall]: https://developer.apple.com/forums/thread/806834
[262]: https://developer.apple.com/forums/thread/815316
[dead]: https://developer.apple.com/documentation/xcode/sigkill
[extguide]: https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/ExtensionScenarios.html
[jobinfo]: https://developer.android.com/reference/android/app/job/JobInfo.Builder
[power]: https://developer.android.com/topic/performance/power/power-details
[bucket]: https://developer.android.com/topic/performance/appstandby
[uidt]: https://developer.android.com/develop/background-work/background-tasks/uidt
[fgs]: https://developer.android.com/develop/background-work/services/fgs/timeout
[doze]: https://developer.android.com/training/monitoring-device-state/doze-standby
[kill]: https://dontkillmyapp.com/
[partial]: https://developer.android.com/about/versions/14/changes/partial-photo-video-access
[play]: https://support.google.com/googleplay/android-developer/answer/14115180
