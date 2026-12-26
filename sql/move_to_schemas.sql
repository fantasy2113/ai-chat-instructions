-- Run once after quicksaves.sql on the legacy layout.
-- Moves existing tables and preserves their data, indexes, constraints and privileges.
BEGIN;
CREATE SCHEMA bookshelf;
ALTER TABLE public.chat_memory SET SCHEMA memory;
ALTER TABLE public.bookshelf SET SCHEMA bookshelf;
ALTER TABLE bookshelf.bookshelf RENAME TO books;

CREATE OR REPLACE FUNCTION memory.list()
 RETURNS TABLE(namespace text, memory_key text, updated_at timestamp with time zone)
 LANGUAGE sql
 STABLE
AS $function$
 SELECT m.namespace,m.memory_key,m.updated_at FROM memory.chat_memory m WHERE starts_with(m.memory_key,'qs_') ORDER BY m.updated_at DESC,m.namespace,m.memory_key
$function$
;
CREATE OR REPLACE FUNCTION memory.open_save(p_name text, p_namespace text DEFAULT NULL::text)
 RETURNS TABLE(namespace text, memory_key text, version bigint, updated_at timestamp with time zone, data jsonb)
 LANGUAGE sql
 STABLE
AS $function$
  WITH input AS (SELECT memory.key_name(p_name) AS k),
  ranked AS (
    SELECT m.namespace,m.memory_key,m.updated_at,
      CASE WHEN m.memory_key=k THEN 0
           WHEN lower(m.memory_key)=lower(k) THEN 1
           WHEN starts_with(lower(m.memory_key),lower(k)) THEN 2
           ELSE 3 END AS priority
    FROM memory.list() m CROSS JOIN input
    WHERE (p_namespace IS NULL OR m.namespace=p_namespace)
      AND strpos(lower(substr(m.memory_key,4)),lower(substr(k,4)))>0
  ), best AS (
    SELECT r.*,count(*) OVER () AS hits FROM ranked r
    WHERE priority=(SELECT min(priority) FROM ranked)
  )
  SELECT b.namespace,b.memory_key,v.version,b.updated_at,
         CASE WHEN b.hits=1 THEN m.data END
  FROM best b JOIN memory.chat_memory m USING(namespace,memory_key)
  LEFT JOIN LATERAL (
    SELECT h.version FROM memory.versions h
    WHERE h.namespace=b.namespace AND h.memory_key=b.memory_key
      AND h.updated_at=m.updated_at AND h.data=m.data
    ORDER BY h.version DESC LIMIT 1
  ) v ON true ORDER BY b.namespace,b.memory_key
$function$
;
CREATE OR REPLACE FUNCTION memory.search(p_term text)
 RETURNS TABLE(namespace text, memory_key text, updated_at timestamp with time zone)
 LANGUAGE sql
 STABLE
AS $function$
 SELECT m.namespace,m.memory_key,m.updated_at FROM memory.chat_memory m WHERE starts_with(m.memory_key,'qs_') AND btrim(p_term)<>'' AND (strpos(lower(m.memory_key),lower(p_term))>0 OR strpos(lower(m.namespace),lower(p_term))>0 OR strpos(lower(m.data::text),lower(p_term))>0) ORDER BY m.updated_at DESC,m.namespace,m.memory_key
$function$
;
CREATE OR REPLACE FUNCTION memory.write_save(p_namespace text, p_name text, p_data jsonb, p_expected bigint, p_restore bigint)
 RETURNS TABLE(namespace text, memory_key text, version bigint, updated_at timestamp with time zone)
 LANGUAGE sql
AS $function$
  WITH input AS (
    SELECT p_namespace AS ns,memory.key_name(p_name) AS k
    WHERE btrim(p_namespace)<>'' AND p_expected>=0
      AND ((p_restore IS NULL AND jsonb_typeof(p_data)='object') OR p_restore BETWEEN 1 AND p_expected)
  ), created AS (
    INSERT INTO memory.chat_memory AS m(namespace,memory_key,data)
    SELECT ns,k,p_data FROM input WHERE k IS NOT NULL AND p_expected=0 AND p_restore IS NULL
      AND NOT EXISTS (SELECT FROM memory.versions h WHERE h.namespace=ns AND lower(h.memory_key)=lower(k))
    ON CONFLICT DO NOTHING
    RETURNING m.namespace,m.memory_key,m.updated_at,m.data
  ), changed AS (
    UPDATE memory.chat_memory AS m
    SET data=CASE WHEN p_restore IS NULL THEN m.data || p_data ELSE old.data END,
        updated_at=greatest(clock_timestamp(),m.updated_at+interval '1 microsecond')
    FROM input i JOIN memory.versions cur ON cur.namespace=i.ns AND cur.memory_key=i.k AND cur.version=p_expected
    LEFT JOIN memory.versions old ON old.namespace=i.ns AND old.memory_key=i.k AND old.version=p_restore
    WHERE m.namespace=i.ns AND m.memory_key=i.k AND m.updated_at=cur.updated_at AND m.data=cur.data
      AND (p_restore IS NULL OR old.version IS NOT NULL)
      AND NOT EXISTS (SELECT FROM memory.versions h WHERE h.namespace=i.ns AND h.memory_key=i.k AND h.version>p_expected)
    RETURNING m.namespace,m.memory_key,m.updated_at,m.data
  )
  INSERT INTO memory.versions AS v(namespace,memory_key,version,updated_at,data,restored_from)
  SELECT x.namespace,x.memory_key,p_expected+1,x.updated_at,x.data,p_restore
  FROM (SELECT * FROM created UNION ALL SELECT * FROM changed) x
  RETURNING v.namespace,v.memory_key,v.version,v.updated_at
$function$
;

COMMIT;
