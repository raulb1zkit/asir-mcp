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
