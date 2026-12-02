-- Deletes an entry together with its children, or nothing at all: as soon as one
-- of the rows may not be deleted by this author, no row is removed.
WITH tree AS (
  SELECT "PjNr", "E1", "E2", "E3", "EREArt", "Autor"
  FROM "Events"
  WHERE "PjNr" = $1
  AND "E1" = $2
  AND ($3::int = 0 OR "E2" = $3::int)
  AND ($4::int = 0 OR "E3" = $4::int)
  AND "EREArt" IN (5100, 5200, 5201, 5202, 5203, 5204)
)
DELETE FROM "Events"
WHERE "PjNr" = $1
AND "E1" = $2
AND ($3::int = 0 OR "E2" = $3::int)
AND ($4::int = 0 OR "E3" = $4::int)
AND "EREArt" IN (5100, 5200, 5201, 5202, 5203, 5204)
AND NOT EXISTS (
  SELECT 1 FROM tree
  WHERE NOT (tree."EREArt" IN (5201, 5202, 5203, 5204) OR COALESCE(tree."Autor" = $5, false))
)
RETURNING *
;
