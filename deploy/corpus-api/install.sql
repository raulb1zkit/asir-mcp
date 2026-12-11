-- Instalador único de la API HTTPS del corpus (PostgreSQL 17 / Supabase SQL Editor).
-- Incluye la optimización server-side de input_sha256 en asir.embedding_windows.
-- Sustituir UUID_DEL_LECTOR y UUID_DEL_ESCRITOR por los User UID reales antes de ejecutar.
BEGIN;
SELECT set_config('asir.reader_uid', 'UUID_DEL_LECTOR', true);
SELECT set_config('asir.writer_uid', 'UUID_DEL_ESCRITOR', true);

-- Optimización server-side de input_sha256 en asir.embedding_windows.
-- Evita el JOIN completo sobre asir.chunks (TOAST) durante checks() manteniendo
-- derivación 100% en PostgreSQL (trigger + refresh_window_input_hashes).
ALTER TABLE asir.embedding_windows ADD COLUMN IF NOT EXISTS input_sha256 text;
DO $$ BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='asir.embedding_windows'::regclass AND conname='embedding_windows_input_sha256_check') THEN
  ALTER TABLE asir.embedding_windows ADD CONSTRAINT embedding_windows_input_sha256_check
   CHECK (input_sha256 IS NULL OR input_sha256 ~ '^[0-9a-f]{64}$');
 END IF;
END $$;
CREATE OR REPLACE FUNCTION asir.window_input_sha256(p_chunk_id text, p_char_start integer, p_char_end integer) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 WITH pref AS (
  SELECT
   min(('passage: '||s.subject||' | '||left(s.section,120)||' | '||left(s.title,160)||E'\n') COLLATE "C") AS min_prefix,
   (array_agg('passage: '||s.subject||' | '||left(s.section,120)||' | '||left(s.title,160)||E'\n' ORDER BY ci.ordinal))[1] AS first_prefix
  FROM asir.citations ci JOIN asir.citation_sources s ON s.citation_id=ci.id
  WHERE ci.chunk_id = p_chunk_id
 )
 SELECT encode(sha256(convert_to(
  (CASE WHEN m.context='stable-subject-section-title-v2' THEN p.min_prefix ELSE p.first_prefix END)
  || substring(c.text FROM p_char_start+1 FOR p_char_end-p_char_start),'UTF8')),'hex')
 FROM asir.chunks c CROSS JOIN pref p CROSS JOIN asir.embedding_metadata m
 WHERE c.id = p_chunk_id
$$;
CREATE OR REPLACE FUNCTION asir.embedding_windows_set_input_sha256() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
 NEW.input_sha256 := asir.window_input_sha256(NEW.chunk_id, NEW.char_start, NEW.char_end);
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS embedding_windows_input_sha256_trg ON asir.embedding_windows;
CREATE TRIGGER embedding_windows_input_sha256_trg
 BEFORE INSERT OR UPDATE OF chunk_id, char_start, char_end ON asir.embedding_windows
 FOR EACH ROW EXECUTE FUNCTION asir.embedding_windows_set_input_sha256();
CREATE OR REPLACE FUNCTION asir.refresh_window_input_hashes(chunk_ids text[] DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE updated bigint;
BEGIN
 WITH pref AS (
  SELECT ci.chunk_id,
   min(('passage: '||s.subject||' | '||left(s.section,120)||' | '||left(s.title,160)||E'\n') COLLATE "C") AS min_prefix,
   (array_agg('passage: '||s.subject||' | '||left(s.section,120)||' | '||left(s.title,160)||E'\n' ORDER BY ci.ordinal))[1] AS first_prefix
  FROM asir.citations ci JOIN asir.citation_sources s ON s.citation_id=ci.id
  WHERE chunk_ids IS NULL OR ci.chunk_id = ANY(chunk_ids)
  GROUP BY ci.chunk_id
 ), calc AS (
  SELECT w.id,
   encode(sha256(convert_to(
    (CASE WHEN m.context='stable-subject-section-title-v2' THEN p.min_prefix ELSE p.first_prefix END)
    || substring(c.text FROM w.char_start+1 FOR w.char_end-w.char_start),'UTF8')),'hex') AS computed
  FROM asir.embedding_windows w
  JOIN asir.chunks c ON c.id=w.chunk_id
  JOIN pref p ON p.chunk_id=w.chunk_id
  CROSS JOIN asir.embedding_metadata m
  WHERE chunk_ids IS NULL OR w.chunk_id = ANY(chunk_ids)
 )
 UPDATE asir.embedding_windows w SET input_sha256 = calc.computed
 FROM calc WHERE w.id = calc.id AND w.input_sha256 IS DISTINCT FROM calc.computed;
 GET DIAGNOSTICS updated = ROW_COUNT;
 RETURN updated;
END $$;
SELECT asir.refresh_window_input_hashes(NULL);
CREATE OR REPLACE VIEW asir.rag_rows WITH (security_invoker=true) AS
 WITH reference_segments AS (
  SELECT s.citation_id, jsonb_agg(jsonb_build_object('source_unit_id',s.source_unit_id,'locator',s.locator,
   'start',s.start_char,'end',s.end_char,'method',s.method,'quality',s.quality) ORDER BY s.ordinal) AS segments
  FROM asir.citation_segments s GROUP BY s.citation_id
 ), embedding_config_hash AS (
  SELECT asir.rag_hash(jsonb_build_object('model_fingerprint',m.model_fingerprint,
   'model_repository',m.model_repository,'model_revision',m.model_revision,'dimensions',m.dimensions,
   'max_tokens',m.max_tokens,'overlap_tokens',m.overlap_tokens,'context',m.context)) AS h
  FROM asir.embedding_metadata m
 )
 SELECT 'sources'::text AS kind, s.sha256 AS physical_id, jsonb_build_object(
  'sha256',s.sha256,'subject',s.subject,'section',s.section,'title',s.title,
  'filename',s.filename,'url',s.url,'mime',s.mime,'path',s.path) AS payload FROM asir.sources s
 UNION ALL
 SELECT 'occurrences', o.source_key, jsonb_build_object(
  'sha256',o.sha256,'subject',o.subject,'section',o.section,'title',o.title,
  'filename',o.filename,'url',o.url,'mime',o.mime,'path',o.path,
  'source_key',o.source_key,'moodle_active',o.moodle_active) FROM asir.source_occurrences o
 UNION ALL
 SELECT 'chunks', c.id, jsonb_build_object(
  'id',c.id,'text',c.text,'text_sha256',c.text_sha256,'characters',c.characters,
  'warnings',c.warnings,'requires_review',c.requires_review,
  'titles',(SELECT jsonb_agg(x ORDER BY x COLLATE "C") FROM (SELECT DISTINCT unnest(string_to_array(c.titles,E'\n')) AS x) q),
  'sections', CASE WHEN c.sections = '' THEN jsonb_build_array(''::text)
    ELSE (SELECT jsonb_agg(x ORDER BY x COLLATE "C") FROM (SELECT DISTINCT unnest(string_to_array(c.sections,E'\n')) AS x) q) END
 ) FROM asir.chunks c
 UNION ALL
 SELECT 'references', c.id::text, jsonb_build_object(
  'chunk_id',c.chunk_id,'source_sha256',c.source_sha256,'source_key',c.source_key,
  'method',c.method,'previous_chunk_id',c.previous_chunk_id,'next_chunk_id',c.next_chunk_id,
  'segments', coalesce(r.segments,'[]'::jsonb)
 ) FROM asir.citations c LEFT JOIN reference_segments r ON r.citation_id=c.id
 UNION ALL
 SELECT 'vectors', w.id::text, jsonb_build_object(
  'chunk_id',w.chunk_id,'char_start',w.char_start,'char_end',w.char_end,'tokens',w.tokens,
  'input_sha256',coalesce(w.input_sha256, asir.window_input_sha256(w.chunk_id,w.char_start,w.char_end)),
  'vector_hex',encode(substring(extensions.vector_send(w.embedding) FROM 5),'hex'),
  'config_hash',ec.h
 ) FROM asir.embedding_windows w CROSS JOIN embedding_config_hash ec
 UNION ALL
 SELECT 'config', 'embedding', jsonb_build_object('model_fingerprint',m.model_fingerprint,
   'model_repository',m.model_repository,'model_revision',m.model_revision,'dimensions',m.dimensions,
   'max_tokens',m.max_tokens,'overlap_tokens',m.overlap_tokens,'context',m.context)
 FROM asir.embedding_metadata m
 UNION ALL
 SELECT 'config', 'pipeline', jsonb_build_object('schema_version',c.schema_version,
   'chunker_version',c.chunker_version,'config',coalesce(c.report->'config','{}'::jsonb))
 FROM asir.corpus c;
REVOKE ALL ON asir.rag_rows FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION asir.window_input_sha256(text,integer,integer),
 asir.embedding_windows_set_input_sha256(), asir.refresh_window_input_hashes(text[]) FROM PUBLIC;
DO $$ BEGIN
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='asir_ingest') THEN
  GRANT SELECT ON asir.rag_rows TO asir_ingest;
  GRANT EXECUTE ON FUNCTION asir.window_input_sha256(text,integer,integer),
   asir.embedding_windows_set_input_sha256(), asir.refresh_window_input_hashes(text[]) TO asir_ingest;
 END IF;
END $$;

-- Ejecutar dentro de una transacción, con asir.reader_uid y asir.writer_uid configurados.
CREATE ROLE asir_https_read NOLOGIN;
CREATE ROLE asir_https_write NOLOGIN;
GRANT asir_https_read, asir_https_write TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
CREATE SCHEMA asir_api;
REVOKE ALL ON SCHEMA asir_api FROM PUBLIC, anon, authenticated, service_role;
CREATE TABLE asir_api.identities (
    purpose text PRIMARY KEY, uid uuid NOT NULL UNIQUE,
    CHECK (purpose IN ('reader','writer'))
);
INSERT INTO asir_api.identities VALUES
    ('reader',current_setting('asir.reader_uid')::uuid), ('writer',current_setting('asir.writer_uid')::uuid);
REVOKE ALL ON asir_api.identities FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON asir_api.identities TO asir_https_read, asir_https_write;
GRANT USAGE,CREATE ON SCHEMA asir_api TO asir_https_read, asir_https_write;
GRANT USAGE ON SCHEMA asir,extensions TO asir_https_read,asir_https_write;
GRANT SELECT ON asir.corpus,asir.embedding_metadata,asir.sources,asir.source_occurrences,asir.chunks,
 asir.citations,asir.citation_sources,asir.citation_segments,asir.embedding_windows,asir.rag_head
 TO asir_https_read,asir_https_write;
CREATE POLICY rag_head_https_read ON asir.rag_head FOR SELECT TO asir_https_read USING (true);
GRANT INSERT,UPDATE,DELETE ON asir.sources,asir.source_occurrences,asir.chunks,asir.citations,
 asir.citation_segments,asir.embedding_windows TO asir_https_write;
GRANT UPDATE ON asir.corpus,asir.embedding_metadata,asir.rag_head TO asir_https_write;
GRANT SELECT,INSERT ON asir.rag_operations TO asir_https_write;
GRANT SELECT ON asir.rag_rows TO asir_https_write;
GRANT EXECUTE ON FUNCTION asir.rag_hash(jsonb),asir.rag_canonical(jsonb),asir.norm_text(text),
 asir.window_input_sha256(text,integer,integer),asir.embedding_windows_set_input_sha256(),
 asir.refresh_window_input_hashes(text[]) TO asir_https_write;
CREATE POLICY rag_head_https_write ON asir.rag_head TO asir_https_write USING (true) WITH CHECK(true);
CREATE POLICY rag_ops_https_write ON asir.rag_operations TO asir_https_write USING (true) WITH CHECK(true);
CREATE FUNCTION asir_api.require_identity(wanted text) RETURNS void
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM asir_api.identities WHERE purpose=wanted AND
   uid::text=(current_setting('request.jwt.claims',true)::jsonb->>'sub')) THEN
   RAISE insufficient_privilege USING MESSAGE='corpus_identity_denied';
 END IF;
END $$;
REVOKE ALL ON FUNCTION asir_api.require_identity(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION asir_api.require_identity(text) TO asir_https_read,asir_https_write;

SET LOCAL ROLE asir_https_read;
CREATE FUNCTION asir_api.read(op text,args jsonb,expected text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' SET statement_timeout='30s' AS $$
DECLARE
 v text; result jsonb; subj text:=args->>'subject'; unit text:=args->>'section';
 native boolean:=coalesce((args->>'native')::boolean,false);
 q text:=args->>'q'; n integer:=(args->>'limit')::int;
BEGIN
 PERFORM asir_api.require_identity('reader');
 SELECT version INTO STRICT v FROM asir.rag_head WHERE id=1;
 IF op='health' THEN
   RETURN jsonb_build_object('database',current_database(),'corpus_id',(SELECT corpus_sha256 FROM asir.corpus WHERE id=1),
     'chunks',(SELECT count(*) FROM asir.chunks),'windows',(SELECT count(*) FROM asir.embedding_windows));
 ELSIF op='metadata' THEN
   SELECT jsonb_build_object('schema_version',c.schema_version,'version',v,'corpus_sha256',c.corpus_sha256,
     'model_fingerprint',m.model_fingerprint,'model_repository',m.model_repository,'model_revision',m.model_revision,
     'dimensions',m.dimensions,'max_tokens',m.max_tokens,'overlap_tokens',m.overlap_tokens,
     'context',m.context,'vectors_sha256',m.vectors_sha256) INTO STRICT result
   FROM asir.corpus c JOIN asir.embedding_metadata m USING(id,corpus_sha256) WHERE c.id=1 AND c.schema_version=1;
   RETURN result;
 END IF;
 IF expected IS DISTINCT FROM v THEN RAISE EXCEPTION 'corpus_version_changed'; END IF;
 IF op='catalog' THEN
   SELECT jsonb_agg(t ORDER BY name) INTO result FROM (
    SELECT subject AS name,array_agg(DISTINCT section ORDER BY section) AS units,count(DISTINCT sha256) AS sources
    FROM asir.citation_sources WHERE subject IN(SELECT jsonb_array_elements_text(args->'subjects')) GROUP BY subject
   ) t;
 ELSIF subj IS NULL OR length(subj) NOT BETWEEN 1 AND 40 THEN RAISE EXCEPTION 'subject_required';
 ELSIF op='chunks' THEN
   IF jsonb_array_length(args->'ids')>100 THEN RAISE EXCEPTION 'invalid_limit'; END IF;
   SELECT jsonb_agg(t ORDER BY ordinal,citation_ordinal,segment_ordinal) INTO result FROM (
    SELECT c.id,c.ordinal,c.text,c.text_sha256,c.characters,c.warnings,c.requires_review,
     ci.id citation_id,ci.ordinal citation_ordinal,ci.method,ci.previous_chunk_id,ci.next_chunk_id,
     s.sha256 source_sha256,s.subject,s.section,s.title,s.filename,s.url,s.mime,s.path,s.moodle_active,
     seg.ordinal segment_ordinal,seg.source_unit_id,seg.locator,seg.start_char,seg.end_char,
     seg.method segment_method,seg.quality FROM asir.chunks c JOIN asir.citations ci ON ci.chunk_id=c.id
     JOIN asir.citation_sources s ON s.citation_id=ci.id JOIN asir.citation_segments seg ON seg.citation_id=ci.id
     WHERE c.id IN (SELECT jsonb_array_elements_text(args->'ids')) AND s.subject=subj AND (unit IS NULL OR s.section=unit)
       AND (NOT native OR ci.method='native')
   ) t;
 ELSIF n IS NULL OR n NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'invalid_limit';
 ELSIF op='vector' THEN
   SELECT jsonb_agg(t ORDER BY score DESC,chunk_id) INTO result FROM (
    SELECT chunk_id,char_start,char_end,tokens,1-distance AS score FROM (
     SELECT DISTINCT ON(w.chunk_id) w.chunk_id,w.char_start,w.char_end,w.tokens,
      w.embedding OPERATOR(extensions.<=>) q::extensions.vector AS distance FROM asir.embedding_windows w
     WHERE EXISTS (SELECT 1 FROM asir.citations ci JOIN asir.citation_sources s ON s.citation_id=ci.id
       WHERE ci.chunk_id=w.chunk_id AND s.subject=subj AND (unit IS NULL OR s.section=unit) AND (NOT native OR ci.method='native'))
     ORDER BY w.chunk_id,distance
    ) a ORDER BY distance,chunk_id LIMIT n
   ) t;
 ELSIF op IN ('literal','fts') THEN
   SELECT jsonb_agg(t ORDER BY ordering,id) INTO result FROM (
    SELECT c.id, CASE WHEN op='fts' THEN ts_rank('{0.1,0.2,0.5,1.0}'::float4[],c.search_vector,to_tsquery('simple',q)) END score,
      CASE WHEN op='literal' THEN length(c.text) ELSE -ts_rank('{0.1,0.2,0.5,1.0}'::float4[],c.search_vector,to_tsquery('simple',q)) END ordering
    FROM asir.chunks c WHERE CASE WHEN op='literal' THEN strpos(c.text,q)>0 ELSE c.search_vector @@ to_tsquery('simple',q) END
     AND EXISTS (SELECT 1 FROM asir.citations ci JOIN asir.citation_sources s ON s.citation_id=ci.id
       WHERE ci.chunk_id=c.id AND s.subject=subj AND (unit IS NULL OR s.section=unit) AND (NOT native OR ci.method='native'))
    ORDER BY ordering,c.id LIMIT n
   ) t;
 ELSE RAISE EXCEPTION 'invalid_read_operation';
 END IF;
 RETURN coalesce(result,'[]'::jsonb);
END $$;
RESET ROLE;
CREATE FUNCTION public.asir_corpus_read(op text,args jsonb,expected text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT asir_api.read(op,args,expected) $$;
REVOKE ALL ON FUNCTION public.asir_corpus_read(text,jsonb,text),asir_api.read(text,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA asir_api TO authenticated;
GRANT EXECUTE ON FUNCTION public.asir_corpus_read(text,jsonb,text),asir_api.read(text,jsonb,text) TO authenticated;
REVOKE CREATE ON SCHEMA asir_api FROM asir_https_read;

SET LOCAL ROLE asir_https_write;
CREATE TABLE asir_api.delta_rows (
 oid text, kind text, key text, base text NOT NULL,target text NOT NULL,
 old_hash text, payload jsonb, physical_id bigint, PRIMARY KEY (oid,kind,key)
);
REVOKE ALL ON asir_api.delta_rows FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION asir_api.checks() RETURNS jsonb
LANGUAGE sql STABLE SET search_path='' AS $$
 WITH cfg AS MATERIALIZED (
  SELECT asir.rag_hash(jsonb_build_object('model_fingerprint',m.model_fingerprint,
   'model_repository',m.model_repository,'model_revision',m.model_revision,'dimensions',m.dimensions,
   'max_tokens',m.max_tokens,'overlap_tokens',m.overlap_tokens,'context',m.context)) AS h
  FROM asir.embedding_metadata m
 ), hashed AS MATERIALIZED (
  SELECT kind,asir.rag_hash(payload) h FROM asir.rag_rows WHERE kind<>'vectors'
  UNION ALL
  SELECT 'vectors'::text, encode(sha256(convert_to(
   '{"char_end":'||w.char_end||',"char_start":'||w.char_start||
   ',"chunk_id":'||to_jsonb(w.chunk_id)::text||
   ',"config_hash":'||to_jsonb(cfg.h)::text||
   ',"input_sha256":'||to_jsonb(coalesce(w.input_sha256,asir.window_input_sha256(w.chunk_id,w.char_start,w.char_end)))::text||
   ',"tokens":'||w.tokens||
   ',"vector_hex":"'||encode(substring(extensions.vector_send(w.embedding) FROM 5),'hex')||'"}','UTF8')),'hex')
  FROM asir.embedding_windows w CROSS JOIN cfg
 ),
 sums AS (SELECT kind,count(*) n,string_agg(h,'' ORDER BY h COLLATE "C") hashes FROM hashed GROUP BY kind)
 SELECT jsonb_object_agg(k,jsonb_build_object('count',coalesce(n,0),'sha256',
   encode(sha256(convert_to(coalesce(hashes,''),'UTF8')),'hex')))
 FROM unnest(ARRAY['sources','occurrences','chunks','references','vectors','config']) k LEFT JOIN sums ON kind=k
$$;

CREATE FUNCTION asir_api.delta(op text,oid text,args jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET statement_timeout='180s' SET lock_timeout='30s' AS $$
DECLARE
 b text:=args->>'base'; t text:=args->>'target'; h asir.rag_head; rec asir.rag_operations;
 row asir_api.delta_rows; v jsonb; seg jsonb; i bigint; cid bigint; next_id bigint;
 ord integer; chosen bigint; first_id bigint; chosen_ord int; tmp_ord int; first_ord int;
 actual jsonb; config jsonb:=args->'config'; a int; old_ctx text; touched text[];
BEGIN
 PERFORM asir_api.require_identity('writer');
 IF oid IS NULL OR length(oid) NOT BETWEEN 1 AND 128 THEN RAISE EXCEPTION 'invalid_operation_id'; END IF;
 IF op='operation' THEN
   SELECT * INTO rec FROM asir.rag_operations o WHERE o.operation_id=oid;
   RETURN CASE WHEN FOUND THEN to_jsonb(rec) ELSE 'null'::jsonb END;
 END IF;
 IF op NOT IN ('stage','resolve','commit') OR b IS NULL OR t IS NULL THEN RAISE EXCEPTION 'invalid_delta'; END IF;
 -- Serializa también el último lote frente al commit/reintento de la misma operación.
 PERFORM pg_advisory_xact_lock(hashtextextended(oid,1));
 SELECT * INTO rec FROM asir.rag_operations o WHERE o.operation_id=oid;
 IF FOUND AND (rec.base_version<>b OR rec.target_version<>t) THEN RAISE EXCEPTION 'operation_id_reused'; END IF;
 IF op='stage' THEN
   IF rec.operation_id IS NOT NULL THEN RETURN '{}'::jsonb; END IF;
   IF jsonb_typeof(args->'rows') IS DISTINCT FROM 'array' OR pg_column_size(args)>4194304 THEN RAISE EXCEPTION 'invalid_batch'; END IF;
   INSERT INTO asir_api.delta_rows AS d(oid,kind,key,base,target,old_hash,payload)
     SELECT delta.oid,x.kind,x.key,b,t,x.old_hash,x.payload FROM jsonb_to_recordset(args->'rows')
       AS x(kind text,key text,old_hash text,payload jsonb)
     WHERE x.kind IN ('sources','occurrences','chunks','references','vectors','prefix')
     ON CONFLICT ON CONSTRAINT delta_rows_pkey DO UPDATE SET base=excluded.base WHERE
       (d.base,d.target,d.old_hash,d.payload) IS NOT DISTINCT FROM
       (excluded.base,excluded.target,excluded.old_hash,excluded.payload);
   GET DIAGNOSTICS a=ROW_COUNT;
   IF a<>jsonb_array_length(args->'rows') THEN RAISE EXCEPTION 'conflicting_batch'; END IF;
   RETURN '{}'::jsonb;
 END IF;
 PERFORM pg_advisory_xact_lock(hashtext('asir-import'));
 LOCK TABLE asir.corpus,asir.embedding_metadata,asir.sources,asir.source_occurrences,asir.chunks,
   asir.citations,asir.citation_segments,asir.embedding_windows IN SHARE ROW EXCLUSIVE MODE;
 SELECT * INTO STRICT h FROM asir.rag_head WHERE id=1 FOR UPDATE;
 IF h.version IS DISTINCT FROM (CASE WHEN rec.operation_id IS NULL THEN b ELSE t END)
    OR NOT EXISTS (SELECT 1 FROM asir.corpus c JOIN asir.embedding_metadata m USING(id,corpus_sha256)
                   WHERE c.id=1 AND c.schema_version=1 AND c.corpus_sha256=h.corpus_id) THEN RAISE EXCEPTION 'base_compare_and_swap_failed'; END IF;
 actual:=asir_api.checks();
 IF actual IS DISTINCT FROM (CASE WHEN rec.operation_id IS NULL THEN args->'base_checks' ELSE args->'target_checks' END)
 THEN RAISE EXCEPTION 'remote_state_mismatch'; END IF;
 IF rec.operation_id IS NOT NULL THEN RETURN to_jsonb(rec); END IF;
 IF op='resolve' THEN RETURN jsonb_build_object('status','not_applied','operation_id',oid); END IF;
 IF b=t THEN RETURN jsonb_build_object('status','unchanged','target_version',t); END IF;
 IF (SELECT count(*) FROM asir_api.delta_rows d WHERE d.oid=delta.oid) IS DISTINCT FROM (args->>'count')::bigint
 OR EXISTS(SELECT 1 FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND (d.base<>b OR d.target<>t))
 THEN RAISE EXCEPTION 'incomplete_delta'; END IF;
 -- Los hashes identifican filas físicas antes de modificar citas o vectores;
 -- solo se escanea cada grupo cuando existen filas con old_hash en el lote.
 IF EXISTS(SELECT 1 FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='references' AND d.old_hash IS NOT NULL) THEN
  WITH hashed AS MATERIALIZED (SELECT physical_id,asir.rag_hash(payload) hash FROM asir.rag_rows WHERE kind='references'),
  matches AS (SELECT d.key,min(r.physical_id)::bigint pid FROM asir_api.delta_rows d
  JOIN hashed r ON d.old_hash=r.hash WHERE d.oid=delta.oid AND d.kind='references' GROUP BY d.key HAVING count(*)=1)
  UPDATE asir_api.delta_rows d SET physical_id=m.pid FROM matches m WHERE d.oid=delta.oid AND d.kind='references' AND d.key=m.key;
 END IF;
 IF EXISTS(SELECT 1 FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='vectors' AND d.old_hash IS NOT NULL) THEN
  WITH cfg AS MATERIALIZED (
   SELECT asir.rag_hash(jsonb_build_object('model_fingerprint',m.model_fingerprint,
    'model_repository',m.model_repository,'model_revision',m.model_revision,'dimensions',m.dimensions,
    'max_tokens',m.max_tokens,'overlap_tokens',m.overlap_tokens,'context',m.context)) AS h
   FROM asir.embedding_metadata m
  ), hashed AS MATERIALIZED (
   SELECT w.id AS physical_id, encode(sha256(convert_to(
    '{"char_end":'||w.char_end||',"char_start":'||w.char_start||
    ',"chunk_id":'||to_jsonb(w.chunk_id)::text||
    ',"config_hash":'||to_jsonb(cfg.h)::text||
    ',"input_sha256":'||to_jsonb(coalesce(w.input_sha256,asir.window_input_sha256(w.chunk_id,w.char_start,w.char_end)))::text||
    ',"tokens":'||w.tokens||
    ',"vector_hex":"'||encode(substring(extensions.vector_send(w.embedding) FROM 5),'hex')||'"}','UTF8')),'hex') AS hash
   FROM asir.embedding_windows w CROSS JOIN cfg
  ), matches AS (SELECT d.key,min(r.physical_id) pid FROM asir_api.delta_rows d
  JOIN hashed r ON d.old_hash=r.hash WHERE d.oid=delta.oid AND d.kind='vectors' GROUP BY d.key HAVING count(*)=1)
  UPDATE asir_api.delta_rows d SET physical_id=m.pid FROM matches m WHERE d.oid=delta.oid AND d.kind='vectors' AND d.key=m.key;
 END IF;
 IF EXISTS(SELECT 1 FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind IN ('references','vectors')
 AND d.old_hash IS NOT NULL GROUP BY d.kind,d.physical_id HAVING d.physical_id IS NULL OR count(*)<>1) THEN RAISE EXCEPTION 'ambiguous_delta'; END IF;
 DELETE FROM asir.embedding_windows w USING asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='vectors' AND d.physical_id=w.id;
 DELETE FROM asir.citations c USING asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='references' AND d.physical_id=c.id;
 SELECT coalesce(max(ordinal),-1)+1 INTO ord FROM asir.chunks;
 SELECT greatest(coalesce((SELECT max(id) FROM asir.citations),0),coalesce(max(d.physical_id),0))+1
 INTO next_id FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='references';
 FOR row IN SELECT d.* FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.payload IS NOT NULL
 ORDER BY array_position(ARRAY['sources','occurrences','chunks','references','prefix','vectors'],d.kind), d.key COLLATE "C" LOOP
 v:=row.payload;
 CASE row.kind
 WHEN 'sources' THEN
   INSERT INTO asir.sources(sha256,subject,section,title,filename,url,mime,path)
   VALUES(v->>'sha256',v->>'subject',v->>'section',v->>'title',v->>'filename',v->>'url',v->>'mime',v->>'path')
   ON CONFLICT(sha256) DO UPDATE SET (subject,section,title,filename,url,mime,path)=
     (excluded.subject,excluded.section,excluded.title,excluded.filename,excluded.url,excluded.mime,excluded.path);
 WHEN 'occurrences' THEN
   INSERT INTO asir.source_occurrences(source_key,sha256,subject,section,title,filename,url,mime,path,moodle_active)
   VALUES(v->>'source_key',v->>'sha256',v->>'subject',v->>'section',v->>'title',v->>'filename',v->>'url',v->>'mime',v->>'path',(v->>'moodle_active')::boolean)
   ON CONFLICT(source_key) DO UPDATE SET (sha256,subject,section,title,filename,url,mime,path,moodle_active)=
    (excluded.sha256,excluded.subject,excluded.section,excluded.title,excluded.filename,excluded.url,excluded.mime,excluded.path,excluded.moodle_active);
 WHEN 'chunks' THEN
   INSERT INTO asir.chunks(id,ordinal,text,text_sha256,characters,warnings,requires_review,titles,sections)
   VALUES(v->>'id',ord,v->>'text',v->>'text_sha256',(v->>'characters')::int,v->'warnings',(v->>'requires_review')::boolean,
     array_to_string(ARRAY(SELECT jsonb_array_elements_text(v->'titles')),chr(10)),
     array_to_string(ARRAY(SELECT jsonb_array_elements_text(v->'sections')),chr(10)))
   ON CONFLICT(id) DO UPDATE SET (text,text_sha256,characters,warnings,requires_review,titles,sections)=
    (excluded.text,excluded.text_sha256,excluded.characters,excluded.warnings,excluded.requires_review,excluded.titles,excluded.sections);
   IF row.old_hash IS NULL THEN ord:=ord+1; END IF;
 WHEN 'references' THEN
   cid:=coalesce(row.physical_id,next_id);
   IF row.physical_id IS NULL THEN next_id:=next_id+1; END IF;
   INSERT INTO asir.citations(id,chunk_id,ordinal,source_sha256,source_key,method,previous_chunk_id,next_chunk_id)
   SELECT cid,v->>'chunk_id',coalesce(max(ordinal),-1)+1,v->>'source_sha256',v->>'source_key',v->>'method',v->>'previous_chunk_id',v->>'next_chunk_id'
   FROM asir.citations WHERE chunk_id=v->>'chunk_id';
   i:=0;
   FOR seg IN SELECT jsonb_array_elements(v->'segments') LOOP
    INSERT INTO asir.citation_segments(citation_id,ordinal,source_unit_id,locator,start_char,end_char,method,quality)
    VALUES(cid,i,seg->>'source_unit_id',seg->'locator',(seg->>'start')::int,(seg->>'end')::int,seg->>'method',seg->>'quality');
    i:=i+1;
   END LOOP;
 WHEN 'prefix' THEN
   SELECT ci.id,ci.ordinal INTO STRICT chosen,chosen_ord FROM asir.citations ci JOIN asir.citation_sources s ON s.citation_id=ci.id
   JOIN asir.chunks c ON c.id=ci.chunk_id WHERE ci.chunk_id=row.key AND encode(sha256(convert_to(
    'passage: '||s.subject||' | '||left(s.section,120)||' | '||left(s.title,160)||chr(10)||
    substring(c.text FROM (v->>'char_start')::int+1 FOR (v->>'char_end')::int-(v->>'char_start')::int),'UTF8')),'hex')=v->>'input_sha256'
    ORDER BY ci.ordinal LIMIT 1;
   SELECT id,ordinal INTO STRICT first_id,first_ord FROM asir.citations WHERE chunk_id=row.key ORDER BY ordinal LIMIT 1;
   IF chosen<>first_id THEN
    SELECT max(ordinal)+1 INTO tmp_ord FROM asir.citations WHERE chunk_id=row.key;
    UPDATE asir.citations SET ordinal=tmp_ord WHERE id=chosen;
    UPDATE asir.citations SET ordinal=chosen_ord WHERE id=first_id;
    UPDATE asir.citations SET ordinal=first_ord WHERE id=chosen;
   END IF;
 WHEN 'vectors' THEN
   INSERT INTO asir.embedding_windows(id,chunk_id,ordinal,char_start,char_end,tokens,embedding)
   SELECT (SELECT coalesce(max(id),0)+1 FROM asir.embedding_windows),v->>'chunk_id',coalesce(max(ordinal),-1)+1,
   (v->>'char_start')::int,(v->>'char_end')::int,(v->>'tokens')::int,(v->>'embedding')::extensions.vector
   FROM asir.embedding_windows WHERE chunk_id=v->>'chunk_id';
 END CASE;
 END LOOP;
 DELETE FROM asir.chunks c USING asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='chunks' AND d.payload IS NULL AND c.id=d.key
 AND NOT EXISTS(SELECT 1 FROM asir.citations ci WHERE ci.chunk_id=c.id);
 GET DIAGNOSTICS a=ROW_COUNT;
 IF a<>(SELECT count(*) FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='chunks' AND d.payload IS NULL) THEN
  RAISE EXCEPTION 'chunk_still_referenced';
 END IF;
 DELETE FROM asir.source_occurrences o USING asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='occurrences' AND d.payload IS NULL AND o.source_key=d.key;
 DELETE FROM asir.sources s USING asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='sources' AND d.payload IS NULL AND s.sha256=d.key;
 v:=config->'pipeline';
 UPDATE asir.corpus SET corpus_sha256=t,schema_version=(v->>'schema_version')::int,chunker_version=v->>'chunker_version',
 report=jsonb_set(report,'{config}',v->'config'),imported_at=now() WHERE id=1;
 v:=config->'embedding';
 SELECT context INTO STRICT old_ctx FROM asir.embedding_metadata WHERE id=1;
 UPDATE asir.embedding_metadata SET corpus_sha256=t,model_fingerprint=v->>'model_fingerprint',model_repository=v->>'model_repository',
 model_revision=v->>'model_revision',dimensions=(v->>'dimensions')::int,max_tokens=(v->>'max_tokens')::int,
 overlap_tokens=(v->>'overlap_tokens')::int,context=v->>'context',imported_at=now() WHERE id=1;
 IF old_ctx IS DISTINCT FROM (v->>'context') THEN
  PERFORM asir.refresh_window_input_hashes(NULL);
 ELSE
  SELECT array_agg(DISTINCT x.touched_id) INTO touched FROM (
   SELECT d.key AS touched_id FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind IN ('chunks','prefix') AND d.payload IS NOT NULL
   UNION
   SELECT d.payload->>'chunk_id' FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind IN ('references','vectors') AND d.payload IS NOT NULL
   UNION
   SELECT ci.chunk_id FROM asir.citations ci
   WHERE ci.source_sha256 IN (SELECT d.key FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='sources' AND d.payload IS NOT NULL)
      OR ci.source_key IN (SELECT d.key FROM asir_api.delta_rows d WHERE d.oid=delta.oid AND d.kind='occurrences' AND d.payload IS NOT NULL)
  ) x WHERE x.touched_id IS NOT NULL;
  IF touched IS NOT NULL THEN
   PERFORM asir.refresh_window_input_hashes(touched);
  END IF;
 END IF;
 actual:=asir_api.checks();
 IF actual IS DISTINCT FROM args->'target_checks' THEN RAISE EXCEPTION 'remote_state_mismatch'; END IF;
 UPDATE asir.rag_head SET version=t,corpus_id=t,updated_at=now() WHERE id=1 AND version=b;
 IF NOT FOUND THEN RAISE EXCEPTION 'base_compare_and_swap_failed'; END IF;
 INSERT INTO asir.rag_operations(operation_id,base_version,target_version,status,checks) VALUES(oid,b,t,'committed_pending_probe',actual) RETURNING * INTO rec;
 DELETE FROM asir_api.delta_rows d WHERE d.oid=delta.oid;
 RETURN to_jsonb(rec);
END $$;
RESET ROLE;
CREATE FUNCTION public.asir_corpus_delta(op text,oid text,args jsonb) RETURNS jsonb
LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT asir_api.delta(op,oid,args) $$;
REVOKE ALL ON FUNCTION asir_api.checks(),asir_api.delta(text,text,jsonb),public.asir_corpus_delta(text,text,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION asir_api.delta(text,text,jsonb),public.asir_corpus_delta(text,text,jsonb) TO authenticated;
REVOKE CREATE ON SCHEMA asir_api FROM asir_https_write;
NOTIFY pgrst,'reload schema';
COMMIT;
