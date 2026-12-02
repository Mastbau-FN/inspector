SELECT 1 AS "found"
FROM "Events"
WHERE "PjNr" = $1
AND "E1" = $2
AND ($3::int = 0 OR "E2" = $3::int)
AND ($4::int = 0 OR "E3" = $4::int)
AND "EREArt" IN (5100, 5200, 5201, 5202, 5203, 5204)
LIMIT 1
;
