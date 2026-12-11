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
