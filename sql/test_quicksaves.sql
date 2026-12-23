-- Run with psql on a test branch after quicksaves.sql.
\set ON_ERROR_STOP on
BEGIN;
DO $test$
DECLARE
  ns text := gen_random_uuid()::text;
  n integer;
BEGIN
  PERFORM memory.save(ns,'abc_one','{"a":1}',0);
  PERFORM memory.save(ns,'abc_two','{}',0);
  PERFORM memory.save(ns,'zabc','{}',0);
  SELECT count(*) INTO n FROM memory.open_save('QS_ABC',ns) WHERE data IS NULL;
  IF n <> 2 THEN RAISE EXCEPTION 'prefix or ambiguity'; END IF;
  IF EXISTS (SELECT FROM memory.load('abc',ns) WHERE data IS NOT NULL)
    THEN RAISE EXCEPTION 'ambiguous data'; END IF;
  PERFORM memory.save(ns,'abc_one','{"b":2}',1);
  IF NOT FOUND THEN RAISE EXCEPTION 'update'; END IF;
  PERFORM memory.save(ns,'abc_one','{"c":3}',1);
  IF FOUND THEN RAISE EXCEPTION 'stale version'; END IF;
  PERFORM memory.save(ns,'abc_one','{}');
  IF FOUND THEN RAISE EXCEPTION 'unversioned update'; END IF;
  IF NOT EXISTS (SELECT FROM memory.open_save('one',ns) WHERE version=2 AND data='{"a":1,"b":2}'::jsonb)
    THEN RAISE EXCEPTION 'merge'; END IF;
  PERFORM memory.restore(ns,'abc_one',1,2);
  IF NOT EXISTS (SELECT FROM memory.open_save('abc_one',ns) WHERE version=3 AND data='{"a":1}'::jsonb)
    THEN RAISE EXCEPTION 'restore'; END IF;
  IF (SELECT count(*) FROM memory.history('abc_one',ns))<>3 THEN RAISE EXCEPTION 'history'; END IF;
  PERFORM memory.save(ns,'abc','{}',0);
  IF (SELECT count(*) FROM memory.load('abc',ns) WHERE memory_key='qs_abc' AND data IS NOT NULL)<>1
    THEN RAISE EXCEPTION 'exact'; END IF;
END
$test$;
ROLLBACK;
