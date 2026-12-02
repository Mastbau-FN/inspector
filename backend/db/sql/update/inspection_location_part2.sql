-- Only the inspection itself (EventID 1910, see #90). Texts the app does not
-- know are sent as null and must keep their stored value.
UPDATE "Events"  
SET 
"LangText" = COALESCE($2,"LangText"),
"Zusatz_Info" = COALESCE($3,"Zusatz_Info"),
"ErDat" = $4 /*aktuelles Datum*/ 
WHERE
"EventID" = 1910
AND "PjNr" = $1
;
