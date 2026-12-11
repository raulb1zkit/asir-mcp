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
