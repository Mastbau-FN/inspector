# Änderungen in Version 290

## Synchronisation

- Änderungen an einem offline angelegten Mangel bleiben erhalten, auch wenn er ein Foto hat.
- Fehlt beim Hochladen ein einzelnes Foto, werden die übrigen trotzdem übertragen.
- Antwortet der Server mit einem Fehler, bleibt die Änderung in der Warteschlange und gilt nicht als gespeichert.
- Die Anzeige endet nach der Synchronisierung zuverlässig; ein Neustart der App ist nicht mehr nötig.
- Die Sync-Ansicht benennt die übertragenen Änderungen verständlich.
- Kann die Liste der Inspektionen nach dem Sync nicht geladen werden, bleiben die lokalen Inspektionen erhalten.

## Mobilfunk

- Die Einstellung für Uploads über Mobilfunk wirkt jetzt. Standardmäßig sind Uploads über Mobilfunk aus; Änderungen bleiben in der Warteschlange und werden im WLAN synchronisiert.
- Ein fehlendes Netzwerk wird zuverlässig erkannt.

## Kamera

- Die Kamera startet direkt, nachdem die Berechtigung zum ersten Mal erteilt wurde.

## Dokumente

- Wird eine Dokumentseite während des Ladens verlassen, öffnet sich das Dokument später nicht mehr unerwartet.

## Löschen

- Lehnt der Server das Löschen eines Eintrags ab, zeigt die App einen Hinweis.

## Hinweis zur Installation

- Vorher alles synchronisieren und ein Backup erstellen. Die neue Version über die vorhandene App installieren, die alte nicht deinstallieren.
