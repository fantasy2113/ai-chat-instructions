BEGIN;
-- Run once in one transaction. Only qs_ records participate.
LOCK TABLE public.chat_memory IN SHARE ROW EXCLUSIVE MODE;

CREATE TABLE memory.versions (
  namespace text NOT NULL,
  memory_key text NOT NULL CHECK (starts_with(memory_key,'qs_')),
  version bigint NOT NULL CHECK (version > 0),
  updated_at timestamptz NOT NULL,
  data jsonb NOT NULL,
  restored_from bigint,
  PRIMARY KEY (namespace,memory_key,version)
);

INSERT INTO memory.versions(namespace,memory_key,version,updated_at,data)
SELECT namespace,memory_key,1,updated_at,data
FROM public.chat_memory WHERE starts_with(memory_key,'qs_');

-- Remove exactly one optional prefix. Treat % and _ literally.
CREATE FUNCTION memory.key_name(p_name text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
  SELECT 'qs_' || nullif(btrim(regexp_replace(btrim(p_name),'^qs_','','i')),'')
$$;

CREATE FUNCTION memory.open_save(p_name text,p_namespace text DEFAULT NULL)
RETURNS TABLE(namespace text,memory_key text,version bigint,updated_at timestamptz,data jsonb)
LANGUAGE sql STABLE AS $$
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
  FROM best b JOIN public.chat_memory m USING(namespace,memory_key)
  LEFT JOIN LATERAL (
    SELECT h.version FROM memory.versions h
    WHERE h.namespace=b.namespace AND h.memory_key=b.memory_key
      AND h.updated_at=m.updated_at AND h.data=m.data
    ORDER BY h.version DESC LIMIT 1
  ) v ON true ORDER BY b.namespace,b.memory_key
$$;

CREATE OR REPLACE FUNCTION memory.load(p_name text,p_namespace text DEFAULT NULL)
RETURNS TABLE(namespace text,memory_key text,updated_at timestamptz,data jsonb)
LANGUAGE sql STABLE AS $$
  SELECT s.namespace,s.memory_key,s.updated_at,s.data FROM memory.open_save(p_name,p_namespace) s
$$;

CREATE FUNCTION memory.info(p_name text,p_namespace text DEFAULT NULL)
RETURNS TABLE(namespace text,memory_key text,version bigint,updated_at timestamptz,summary text)
LANGUAGE sql STABLE AS $$
  SELECT s.namespace,s.memory_key,s.version,s.updated_at,left(s.data->>'summary',600)
  FROM memory.open_save(p_name,p_namespace) s
$$;

CREATE FUNCTION memory.history(p_name text,p_namespace text DEFAULT NULL)
RETURNS TABLE(namespace text,memory_key text,version bigint,updated_at timestamptz,restored_from bigint)
LANGUAGE sql STABLE AS $$
  WITH matches AS (SELECT s.*,count(*) OVER () AS hits FROM memory.open_save(p_name,p_namespace) s)
  SELECT m.namespace,m.memory_key,coalesce(h.version,m.version),coalesce(h.updated_at,m.updated_at),h.restored_from
  FROM matches m LEFT JOIN memory.versions h ON m.hits=1 AND h.namespace=m.namespace AND h.memory_key=m.memory_key
  ORDER BY m.namespace,m.memory_key,h.version DESC
$$;

-- Version 0 creates only. UPDATE rechecks the old snapshot after a concurrent writer commits.
CREATE FUNCTION memory.write_save(p_namespace text,p_name text,p_data jsonb,p_expected bigint,p_restore bigint)
RETURNS TABLE(namespace text,memory_key text,version bigint,updated_at timestamptz)
LANGUAGE sql AS $$
  WITH input AS (
    SELECT p_namespace AS ns,memory.key_name(p_name) AS k
    WHERE btrim(p_namespace)<>'' AND p_expected>=0
      AND ((p_restore IS NULL AND jsonb_typeof(p_data)='object') OR p_restore BETWEEN 1 AND p_expected)
  ), created AS (
    INSERT INTO public.chat_memory AS m(namespace,memory_key,data)
    SELECT ns,k,p_data FROM input WHERE k IS NOT NULL AND p_expected=0 AND p_restore IS NULL
      AND NOT EXISTS (SELECT FROM memory.versions h WHERE h.namespace=ns AND lower(h.memory_key)=lower(k))
    ON CONFLICT DO NOTHING
    RETURNING m.namespace,m.memory_key,m.updated_at,m.data
  ), changed AS (
    UPDATE public.chat_memory AS m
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
$$;

CREATE FUNCTION memory.save(p_namespace text,p_name text,p_data jsonb,p_expected bigint)
RETURNS TABLE(namespace text,memory_key text,version bigint,updated_at timestamptz)
LANGUAGE sql AS $$
  SELECT * FROM memory.write_save(p_namespace,p_name,p_data,p_expected,NULL)
$$;

-- Legacy calls without an expected version can only create.
CREATE OR REPLACE FUNCTION memory.save(p_namespace text,p_name text,p_data jsonb)
RETURNS TABLE(namespace text,memory_key text,updated_at timestamptz)
LANGUAGE sql AS $$
  SELECT s.namespace,s.memory_key,s.updated_at FROM memory.save(p_namespace,p_name,p_data,0) s
$$;

CREATE FUNCTION memory.restore(p_namespace text,p_name text,p_version bigint,p_expected bigint)
RETURNS TABLE(namespace text,memory_key text,version bigint,updated_at timestamptz)
LANGUAGE sql AS $$
  SELECT * FROM memory.write_save(p_namespace,p_name,NULL,p_expected,p_version)
  WHERE p_version IS NOT NULL
$$;
COMMIT;
