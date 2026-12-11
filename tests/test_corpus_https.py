"""Pruebas unitarias y de integración PostgREST/PG17 para la API HTTPS del corpus."""
import base64
import copy
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import ssl
import struct
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
import time
import unittest
from unittest.mock import MagicMock, patch
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from scripts import corpus_https, corpus_https_delta
from scripts.corpus_https import CorpusAPI, CorpusAPIError, HttpsEngine
from scripts.corpus_https_delta import HTTPSPublisher, changes
from scripts.material_service import MaterialError, MaterialService, Settings
from scripts.rag_publish import PublishError
from scripts.rag_versions import build_manifest, plan
from scripts.search_material import SearchFailure
from scripts.supabase_db import vector_literal
from scripts import sync_materials
from tests.test_rag_versions import fixture, rehash_inputs

ROOT = Path(__file__).resolve().parents[1]
SQL_DIR = ROOT / "deploy/corpus-api"
READER_UID = "00000000-0000-4000-8000-000000000001"
WRITER_UID = "00000000-0000-4000-8000-000000000002"
OTHER_UID = "00000000-0000-4000-8000-000000000003"


def _write_private_json(path, payload):
    path = Path(path)
    path.write_text(json.dumps(payload), encoding="utf-8")
    os.chmod(path, 0o600)
    return path


class _ClassicalHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        self.server.requests += 1
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *args):
        pass


class CorpusAPIUnitTests(unittest.TestCase):
    @unittest.skipIf(os.getenv("ASIR_SKIP_TLS_GROUP_TEST") == "1", "Se verifica en la imagen MCP con curl híbrido")
    def test_classical_only_tls_server_rejected_before_http(self):
        with TemporaryDirectory() as tmp:
            cert, key = Path(tmp, "cert.pem"), Path(tmp, "key.pem")
            subprocess.run(
                ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                 "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
                 "-keyout", str(key), "-out", str(cert)],
                capture_output=True, check=True,
            )
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.minimum_version = ssl.TLSVersion.TLSv1_3
            ctx.set_ecdh_curve("X25519")
            ctx.load_cert_chain(cert, key)
            cfg = _write_private_json(Path(tmp, "reader.json"), {
                "project_ref": "abcdefghijklmnopqrst",
                "purpose": "reader",
                "publishable_key": "sb_publishable_synthetic",
                "email": "reader@example.invalid",
                "password": "synthetic-password",
            })
            api = CorpusAPI(cfg, "reader")
            with HTTPServer(("127.0.0.1", 0), _ClassicalHandler) as server:
                server.requests = 0
                server.socket = ctx.wrap_socket(server.socket, server_side=True)
                origin = f"https://127.0.0.1:{server.server_port}"
                thread = Thread(target=server.serve_forever)
                thread.start()
                try:
                    with patch.object(api, "origin", origin), patch.dict(os.environ, {"CURL_CA_BUNDLE": str(cert)}):
                        subprocess.run(
                            ["curl", "-qfsS", "--noproxy", "*", "--curves", "X25519",
                             "--max-time", "5", "-X", "POST", origin + "/rest/v1/rpc/asir_corpus_read"],
                            check=True, capture_output=True,
                        )
                        with self.assertRaises(subprocess.CalledProcessError) as rejected:
                            api.rpc("asir_corpus_read", {"op": "health", "args": {}, "expected": None})
                        self.assertEqual(rejected.exception.returncode, 35)
                        self.assertEqual(server.requests, 1)
                finally:
                    server.shutdown()
                    thread.join()

    def test_identity_config_validation(self):
        with TemporaryDirectory() as tmp:
            bad_purpose = _write_private_json(Path(tmp, "p.json"), {
                "project_ref": "abcdefghijklmnopqrst",
                "purpose": "writer", "publishable_key": "sb_publishable_ok",
                "email": "a@example.invalid", "password": "pw",
            })
            with self.assertRaises(ValueError):
                CorpusAPI(bad_purpose, "reader")
            bad_key = _write_private_json(Path(tmp, "k.json"), {
                "project_ref": "abcdefghijklmnopqrst",
                "purpose": "reader", "publishable_key": "sb_secret_forbidden",
                "email": "a@example.invalid", "password": "pw",
            })
            with self.assertRaises(ValueError):
                CorpusAPI(bad_key, "reader")

    def test_rpc_relogins_once_on_401(self):
        with TemporaryDirectory() as tmp:
            cfg = _write_private_json(Path(tmp, "reader.json"), {
                "project_ref": "abcdefghijklmnopqrst",
                "purpose": "reader", "publishable_key": "sb_publishable_ok",
                "email": "a@example.invalid", "password": "pw",
            })
            api = CorpusAPI(cfg, "reader")
            calls = []

            def fake_post(path, data, token="", timeout=40):
                calls.append((path, token))
                if path.startswith("/auth/"):
                    return {"access_token": f"tok-{len(calls)}", "expires_in": 3600}
                if token == "tok-1":
                    raise CorpusAPIError(401, code="PGRST301", message="jwt_expired")
                return {"ok": True}

            with patch.object(api, "post", side_effect=fake_post):
                self.assertEqual(api.rpc("asir_corpus_read", {"op": "health"}), {"ok": True})
            self.assertEqual([c[0] for c in calls], [
                "/auth/v1/token?grant_type=password",
                "/rest/v1/rpc/asir_corpus_read",
                "/auth/v1/token?grant_type=password",
                "/rest/v1/rpc/asir_corpus_read",
            ])

    def test_https_engine_empty_chunks_and_request_refresh(self):
        api = MagicMock()
        meta1 = {"version": "v1", "corpus_sha256": "v1", "model_fingerprint": "m1", "dimensions": 384}
        meta2 = {"version": "v2", "corpus_sha256": "v2", "model_fingerprint": "m2", "dimensions": 384}
        api.rpc.side_effect = [meta1, meta2]
        engine = HttpsEngine(api, "/tmp/model")
        engine.encoder = object()
        self.assertEqual(engine._chunk_rows([], subject="ASO"), {})
        with self.assertRaises(SearchFailure):
            engine._chunk_rows(["c1"], subject=None)
        with engine.request():
            self.assertEqual(engine.metadata["version"], "v2")
            self.assertIsNone(engine.encoder)
        self.assertEqual(api.rpc.call_count, 2)

    def test_https_engine_catalog_health_and_candidates(self):
        calls = []
        metadata = {"version": "v1", "corpus_sha256": "v1", "model_fingerprint": "m1", "dimensions": 384}
        chunk_id = "chunk:" + "a" * 64

        def rpc(name, payload, timeout=40):
            calls.append((name, payload))
            op = payload["op"]
            self.assertEqual(name, "asir_corpus_read")
            if op == "metadata":
                return metadata
            if op == "health":
                self.assertIsNone(payload["expected"])
            else:
                self.assertEqual(payload["expected"], "v1")
            return {
                "health": {"database": "synthetic", "chunks": 1, "windows": 1},
                "catalog": [{"name": "ASO", "units": ["Unidad 1"], "sources": 1}],
                "literal": [{"id": chunk_id}],
                "fts": [{"id": chunk_id, "score": 0.5}],
                "vector": [{"chunk_id": chunk_id, "char_start": 0, "char_end": 1,
                            "tokens": 1, "score": 1.0}],
            }[op]

        api = MagicMock()
        api.rpc.side_effect = rpc
        engine = HttpsEngine(api, "/tmp/model")
        self.assertEqual(engine.ping(), True)
        self.assertEqual(engine.source_catalog({"ASO"}),
                         [{"name": "ASO", "units": ["Unidad 1"], "sources": 1}])
        self.assertEqual(engine.literal_candidates("Texto", 5, "ASO", None, False),
                         [{"id": chunk_id}])
        self.assertEqual(engine.fts_candidates("texto", 5, "ASO", None, False),
                         [{"id": chunk_id, "score": 0.5}])
        self.assertEqual(engine.vector_candidates([0.5, -0.25], 5, "ASO", None, False),
                         [{"chunk_id": chunk_id, "char_start": 0, "char_end": 1,
                           "tokens": 1, "score": 1.0}])
        self.assertEqual([payload["op"] for _, payload in calls],
                         ["metadata", "health", "catalog", "literal", "fts", "vector"])
        self.assertEqual(calls[2][1]["args"], {"subjects": ["ASO"]})
        self.assertEqual(calls[3][1]["args"], {"q": "Texto", "limit": 5, "subject": "ASO",
                                               "section": None, "native": False})
        self.assertEqual(calls[5][1]["args"]["q"], vector_literal([0.5, -0.25]))

    def test_https_publisher_batches_vectors_and_translates_errors(self):
        data1 = fixture(context="subject-section-title")
        rmap = {}
        for c in data1["chunks"]:
            s = c["citations"][0]["source"]
            rmap[s["url"]] = s.pop("resource_id")
            c["citations"][0].update(previous_chunk_id=None, next_chunk_id=None)
        base = build_manifest(data1, rmap)
        data2 = copy.deepcopy(data1)
        data2["chunks"][0]["citations"][0]["source"]["title"] = "Titulo nuevo"
        target = build_manifest(rehash_inputs(data2), rmap)
        delta = plan(base, target)
        rows = list(changes(base, target, delta))
        vec_rows = [r for r in rows if r["kind"] == "vectors" and r["payload"] is not None]
        self.assertTrue(vec_rows)
        self.assertIsInstance(vec_rows[0]["payload"]["embedding"], str)
        self.assertTrue(vec_rows[0]["payload"]["embedding"].startswith("["))

        synthetic_base = {"rows": {"vectors": {}}}
        synthetic_target = {"rows": {
            "vectors": {"v": {"chunk_id": "chunk:" + "a" * 64, "char_start": 0,
                              "char_end": 1, "tokens": 1,
                              "vector_hex": struct.pack(">2f", 0.5, -0.25).hex()}},
            "config": {"embedding": {"context": "other"}},
        }}
        synthetic_delta = {"actions": {"vectors": {"ADD": ["v"], "REMOVE": [],
                                                    "UPDATE_METADATA": []}}}
        synthetic = list(changes(synthetic_base, synthetic_target, synthetic_delta))
        self.assertEqual(synthetic[0]["payload"], {
            "chunk_id": "chunk:" + "a" * 64, "char_start": 0, "char_end": 1,
            "tokens": 1, "embedding": "[0.5,-0.25]",
        })

        api = MagicMock()
        api.rpc.side_effect = CorpusAPIError(400, code="P0001", message="base_compare_and_swap_failed")
        pub = HTTPSPublisher(api)
        with self.assertRaisesRegex(PublishError, "base_compare_and_swap_failed"):
            pub.resolve("op-1", base, target)
        api.rpc.side_effect = CorpusAPIError(500, code="XX000", message="synthetic")
        with self.assertRaises(CorpusAPIError):
            pub.resolve("op-1", base, target)

        with self.assertRaisesRegex(PublishError, "invalid_operation_id"):
            pub.publish(base, target, "")
        with self.assertRaisesRegex(PublishError, "bootstrap_required"):
            pub.publish(None, target, "op-1")

        blocked = {"version": "b", "checks": {}, "rows": {"config": {"embedding": {}}}}
        anomalous = {"version": "t", "checks": {}, "rows": {"config": {"embedding": {}}}}
        with patch.object(corpus_https_delta, "plan", return_value={"blocked": ["synthetic"]}):
            with self.assertRaisesRegex(PublishError, "anomalous_plan"):
                pub.publish(blocked, anomalous, "op-1")
            with patch.object(corpus_https_delta, "changes", return_value=iter([])):
                api.reset_mock()
                api.rpc.side_effect = None
                api.rpc.return_value = {"status": "unchanged"}
                self.assertEqual(pub.publish(blocked, anomalous, "op-1", allow_anomaly=True),
                                 {"status": "unchanged"})

    def test_https_publisher_batches_by_size(self):
        base = {"version": "b", "checks": {}, "rows": {}}
        target = {"version": "t", "checks": {},
                  "rows": {"config": {"embedding": {"context": "other"}}}}
        rows = [{"kind": "chunks", "key": str(index), "old_hash": None,
                 "payload": "x" * (300 * 1024)} for index in range(3)]
        calls = []

        def rpc(name, payload, timeout=40):
            calls.append(payload)
            return {"operation_id": "oid"} if payload["op"] == "commit" else {}

        api = MagicMock()
        api.rpc.side_effect = rpc
        publisher = HTTPSPublisher(api)
        with patch.object(corpus_https_delta, "plan", return_value={"blocked": []}), \
             patch.object(corpus_https_delta, "changes", return_value=iter(rows)):
            self.assertEqual(publisher.publish(base, target, "oid"), {"operation_id": "oid"})
        stages = [call for call in calls if call["op"] == "stage"]
        self.assertEqual([len(stage["args"]["rows"]) for stage in stages], [1, 1, 1])
        self.assertEqual([call for call in calls if call["op"] == "commit"][0]["args"]["count"], 3)

    def test_settings_accepts_https_backend(self):
        with patch.dict(os.environ, {"ASIR_BACKEND": "https", "ASIR_ALLOWED_SUBJECTS": "ASO"}):
            settings = Settings.from_environment()
        self.assertEqual(settings.backend, "https")
        service = MaterialService(settings, retriever_factory=lambda: None)
        self.addCleanup(lambda: service.worker.shutdown(wait=True, cancel_futures=True))
        self.assertEqual(service.settings.backend, "https")
        with patch.dict(os.environ, {"ASIR_BACKEND": "invalid"}):
            with self.assertRaisesRegex(MaterialError, "invalid_server_backend"):
                Settings.from_environment()

    def test_sync_publish_candidate_https_flow_and_rollback(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            cand = root / "cand"
            cand.mkdir()
            status_path = root / "rag-status.json"
            api_cfg = _write_private_json(root / "writer.json", {
                "project_ref": "abcdefghijklmnopqrst",
                "purpose": "writer", "publishable_key": "sb_publishable_ok",
                "email": "w@example.invalid", "password": "pw",
            })
            base = {"version": "a" * 64, "checks": {}}
            target = {"version": "b" * 64, "checks": {}}
            delta = {"blocked": False, "counts": {"chunks": {"ADD": 1}}}

            pub = MagicMock()
            pub.operation.return_value = None
            pub.publish.return_value = {"status": "committed_pending_probe"}
            pub.resolve.return_value = {"status": "committed_pending_probe"}
            restarts, probes = [], []

            with patch.object(sync_materials, "prepare_delta", return_value=(base, target, delta)), \
                 patch("scripts.corpus_https.CorpusAPI", return_value=MagicMock()), \
                 patch("scripts.corpus_https_delta.HTTPSPublisher", return_value=pub):
                version = sync_materials.publish_candidate(
                    cand, root / "prev", root / "model", root / "unused-db.json", ["ASO"],
                    lambda: restarts.append(1), lambda: probes.append(1),
                    version_root=root / "versioning", status_path=status_path,
                    corpus_api_config=api_cfg,
                )
            self.assertEqual(version, target["version"])
            self.assertEqual(len(restarts), 1)
            self.assertEqual(len(probes), 1)
            self.assertEqual(json.loads(status_path.read_text())["phase"], "published")
            intent = json.loads((cand / "rag-publication.json").read_text())
            self.assertEqual(pub.operation.call_args.args, (intent["rollback_id"],))
            self.assertEqual(pub.publish.call_args.args,
                             (base, target, intent["operation_id"]))
            self.assertEqual(pub.resolve.call_args.args,
                             (intent["operation_id"], base, target))

            # Rollback cuando la sonda falla
            cand2 = root / "cand2"
            cand2.mkdir()
            pub.reset_mock()
            pub.operation.return_value = None
            pub.publish.return_value = {"status": "committed_pending_probe"}
            pub.resolve.return_value = {"status": "committed_pending_probe"}
            restarts.clear()
            with patch.object(sync_materials, "prepare_delta", return_value=(base, target, delta)), \
                 patch("scripts.corpus_https.CorpusAPI", return_value=MagicMock()), \
                 patch("scripts.corpus_https_delta.HTTPSPublisher", return_value=pub):
                with self.assertRaisesRegex(sync_materials.SyncFailure, "publication_failed_previous_corpus_restored"):
                    sync_materials.publish_candidate(
                        cand2, root / "prev", root / "model", root / "unused-db.json", ["ASO"],
                        lambda: restarts.append(1), lambda: (_ for _ in ()).throw(RuntimeError("probe_down")),
                        version_root=root / "versioning", status_path=status_path,
                        corpus_api_config=api_cfg,
                    )
            self.assertEqual(len(restarts), 2)
            self.assertEqual(pub.publish.call_count, 2)
            self.assertEqual(json.loads(status_path.read_text())["phase"], "reverted")
            intent = json.loads((cand2 / "rag-publication.json").read_text())
            self.assertEqual(pub.publish.call_args_list[0].args,
                             (base, target, intent["operation_id"]))
            self.assertEqual(pub.publish.call_args_list[1].args,
                             (target, base, intent["rollback_id"]))
            self.assertEqual(pub.resolve.call_args_list[-1].args,
                             (intent["rollback_id"], target, base))

    def test_install_sql_matches_component_files(self):
        install = (SQL_DIR / "install.sql").read_text(encoding="utf-8")
        roles = (SQL_DIR / "roles.sql").read_text(encoding="utf-8")
        read = (SQL_DIR / "read.sql").read_text(encoding="utf-8")
        optimize = (SQL_DIR / "optimize-checks.sql").read_text(encoding="utf-8")
        delta = (SQL_DIR / "delta.sql").read_text(encoding="utf-8")
        header = (
            "-- Instalador único de la API HTTPS del corpus (PostgreSQL 17 / Supabase SQL Editor).\n"
            "-- Incluye la optimización server-side de input_sha256 en asir.embedding_windows.\n"
            "-- Sustituir UUID_DEL_LECTOR y UUID_DEL_ESCRITOR por los User UID reales antes de ejecutar.\n"
            "BEGIN;\n"
            "SELECT set_config('asir.reader_uid', 'UUID_DEL_LECTOR', true);\n"
            "SELECT set_config('asir.writer_uid', 'UUID_DEL_ESCRITOR', true);\n\n"
        )
        self.assertEqual(install, header + optimize + "\n" + roles + "\n" + read + "\n" + delta + "COMMIT;\n")


DSN = os.environ.get("ASIR_CORPUS_API_TEST_DSN")
OWNER_DSN = os.environ.get("ASIR_CORPUS_API_TEST_OWNER_DSN")
API_URL = os.environ.get("ASIR_CORPUS_API_TEST_URL")
JWT_SECRET = os.environ.get("ASIR_CORPUS_API_TEST_JWT_SECRET")


def _b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def _make_jwt(secret, role, sub=None):
    claims = {"role": role, "exp": int(time.time()) + 300}
    if sub is not None:
        claims["sub"] = sub
    header = _b64url(b'{"alg":"HS256","typ":"JWT"}')
    payload = _b64url(json.dumps(claims, separators=(",", ":")).encode())
    sig = hmac.digest(secret.encode(), header + b"." + payload, hashlib.sha256)
    return (header + b"." + payload + b"." + _b64url(sig)).decode()


class _LocalPostgRESTAPI:
    """Adaptador HTTP local contra el contenedor PostgREST para probar HttpsEngine y HTTPSPublisher."""
    def __init__(self, base_url, token):
        self.base_url = base_url.rstrip("/")
        self.token = token

    def raw_rpc(self, name, args):
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        req = Request(
            f"{self.base_url}/rpc/{name}",
            json.dumps(args, allow_nan=False).encode(),
            headers,
            method="POST",
        )
        try:
            with urlopen(req, timeout=30) as resp:
                raw = resp.read().decode()
                return resp.status, (json.loads(raw) if raw.strip() else None)
        except HTTPError as exc:
            try:
                raw = exc.read().decode()
            finally:
                exc.close()
            try:
                body = json.loads(raw) if raw.strip() else {}
            except ValueError:
                body = {"message": raw}
            return exc.code, body

    def rpc(self, name, args, timeout=40):
        status, body = self.raw_rpc(name, args)
        if status != 200:
            code = body.get("code") if isinstance(body, dict) else None
            msg = body.get("message") if isinstance(body, dict) else None
            raise CorpusAPIError(status, code=code, message=msg)
        return body


@unittest.skipUnless(DSN and API_URL and JWT_SECRET, "Requiere tests/rag/run-corpus-api.sh")
class CorpusAPIPostgRESTTests(unittest.TestCase):
    def connect(self, dsn):
        import psycopg
        from psycopg.rows import dict_row
        return psycopg.connect(dsn, autocommit=True, row_factory=dict_row, prepare_threshold=None)

    def owner_dsn(self):
        if OWNER_DSN:
            return OWNER_DSN
        from psycopg import conninfo
        params = conninfo.conninfo_to_dict(DSN)
        params["user"] = "asir_owner"
        return conninfo.make_conninfo(**params)

    def setUp(self):
        import psycopg
        import numpy as np
        from scripts.import_supabase import create_schema, import_corpus
        from scripts.rag_publish import bootstrap, install_schema

        self.admin = self.connect(DSN)
        self.addCleanup(self.admin.close)
        self.admin.execute("DROP FUNCTION IF EXISTS public.asir_corpus_read(text,jsonb,text)")
        self.admin.execute("DROP FUNCTION IF EXISTS public.asir_corpus_delta(text,text,jsonb)")
        self.admin.execute("DROP SCHEMA IF EXISTS asir_api CASCADE")
        self.admin.execute("DROP SCHEMA IF EXISTS asir CASCADE")
        for role in ("asir_https_read", "asir_https_write"):
            if self.admin.execute("SELECT 1 FROM pg_roles WHERE rolname=%s", (role,)).fetchone():
                if self.admin.execute("SELECT 1 FROM pg_roles WHERE rolname='asir_owner'").fetchone():
                    self.admin.execute("REVOKE " + role + " FROM asir_owner CASCADE")
                self.admin.execute("DROP OWNED BY " + role)
                self.admin.execute("DROP ROLE " + role)
        for role, attributes in (("anon", "NOLOGIN"), ("authenticated", "NOLOGIN"),
                                 ("service_role", "NOLOGIN"), ("authenticator", "LOGIN NOINHERIT")):
            if not self.admin.execute("SELECT 1 FROM pg_roles WHERE rolname=%s", (role,)).fetchone():
                self.admin.execute("CREATE ROLE " + role + " " + attributes)
        self.admin.execute("GRANT anon, authenticated, service_role TO authenticator")
        if not self.admin.execute("SELECT 1 FROM pg_roles WHERE rolname='asir_owner'").fetchone():
            self.admin.execute("CREATE ROLE asir_owner NOSUPERUSER CREATEROLE LOGIN")
        else:
            self.admin.execute("ALTER ROLE asir_owner NOSUPERUSER CREATEROLE LOGIN")
        owner = self.admin.execute(
            "SELECT rolsuper, rolcreaterole FROM pg_roles WHERE rolname='asir_owner'"
        ).fetchone()
        self.assertFalse(owner["rolsuper"])
        self.assertTrue(owner["rolcreaterole"])
        self.admin.execute("CREATE SCHEMA IF NOT EXISTS extensions")
        self.admin.execute("CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions")
        try:
            self.admin.execute("CREATE EXTENSION IF NOT EXISTS unaccent WITH SCHEMA extensions")
        except psycopg.Error:
            self.admin.execute("ROLLBACK")
        from psycopg import sql
        database = self.admin.execute("SELECT current_database() AS name").fetchone()["name"]
        self.admin.execute(sql.SQL("GRANT CREATE ON DATABASE {} TO asir_owner").format(
            sql.Identifier(database)))
        self.admin.execute("GRANT ALL ON SCHEMA public TO asir_owner")
        self.admin.execute("GRANT USAGE ON SCHEMA extensions TO asir_owner")

        # Instalar esquema del corpus como propietario NO superusuario (equivalente al SQL Editor de Supabase).
        self.owner = self.connect(self.owner_dsn())
        self.addCleanup(self.owner.close)
        create_schema(self.owner, grant_reader=False)
        with self.owner.transaction():
            install_schema(self.owner)

        self.data = fixture(context="subject-section-title")
        self.resource_map = {}
        for c in self.data["chunks"]:
            src = c["citations"][0]["source"]
            self.resource_map[src["url"]] = src.pop("resource_id")
            c["citations"][0].update(previous_chunk_id=None, next_chunk_id=None)
        self.data["vectors"] = np.asarray(self.data["vectors"], dtype=np.float32)
        self.data["metadata"]["vectors_sha256"] = hashlib.sha256(self.data["vectors"].tobytes()).hexdigest()
        import_corpus(self.owner, self.data)
        self.base = build_manifest(self.data, self.resource_map)
        bootstrap(self.owner, self.base)

        install_sql = (SQL_DIR / "install.sql").read_text(encoding="utf-8")
        install_sql = install_sql.replace("UUID_DEL_LECTOR", READER_UID).replace("UUID_DEL_ESCRITOR", WRITER_UID)
        # Ejecutar como rol no-superusuario con CREATEROLE (reproduce restricciones del SQL Editor).
        try:
            self.owner.execute(install_sql)
        except psycopg.Error as error:
            try:
                self.owner.execute("ROLLBACK")
            except psycopg.Error:
                pass
            self.assertNotEqual(error.sqlstate, "42501", str(error))
            raise
        # install.sql ya emite NOTIFY pgrst, 'reload schema'; esperamos brevemente y confirmamos disponibilidad.
        time.sleep(0.25)
        reader_api = _LocalPostgRESTAPI(API_URL, _make_jwt(JWT_SECRET, "authenticated", READER_UID))
        status, body = None, None
        for _ in range(150):
            status, body = reader_api.raw_rpc("asir_corpus_read", {"op": "health", "args": {}, "expected": None})
            if status == 200:
                break
            time.sleep(0.1)
        else:
            self.fail(f"PostgREST no recargó el esquema: {status} {body}")
        self.reader_api = reader_api
        self.writer_api = _LocalPostgRESTAPI(API_URL, _make_jwt(JWT_SECRET, "authenticated", WRITER_UID))
        self.other_api = _LocalPostgRESTAPI(API_URL, _make_jwt(JWT_SECRET, "authenticated", OTHER_UID))
        self.service_api = _LocalPostgRESTAPI(API_URL, _make_jwt(JWT_SECRET, "service_role", READER_UID))
        self.anon_api = _LocalPostgRESTAPI(API_URL, None)

    def test_identity_and_role_isolation(self):
        health = {"op": "health", "args": {}, "expected": None}
        op_req = {"op": "operation", "oid": "op-none", "args": {}}
        self.assertIn(self.anon_api.raw_rpc("asir_corpus_read", health)[0], (401, 403, 404))
        self.assertIn(self.anon_api.raw_rpc("asir_corpus_delta", op_req)[0], (401, 403, 404))
        self.assertEqual(self.service_api.raw_rpc("asir_corpus_read", health)[0], 403)
        self.assertEqual(self.service_api.raw_rpc("asir_corpus_delta", op_req)[0], 403)
        st, body = self.other_api.raw_rpc("asir_corpus_read", health)
        self.assertEqual(st, 403)
        self.assertEqual(body.get("message"), "corpus_identity_denied")
        st, body = self.other_api.raw_rpc("asir_corpus_delta", op_req)
        self.assertEqual(st, 403)
        self.assertEqual(body.get("message"), "corpus_identity_denied")
        self.assertEqual(self.writer_api.raw_rpc("asir_corpus_read", health)[0], 403)
        self.assertEqual(self.reader_api.raw_rpc("asir_corpus_delta", op_req)[0], 403)

    def test_read_parity_and_validation(self):
        from scripts.postgres_search import PostgresEngine

        https_engine = HttpsEngine(self.reader_api, "/tmp/unused")
        pg_engine = PostgresEngine.__new__(PostgresEngine)
        pg_engine.connection = self.owner
        pg_engine.model_dir = Path("/tmp/unused")
        pg_engine.encoder = None
        pg_engine._request_depth = 0
        pg_engine.metadata = pg_engine._load_metadata()

        self.assertTrue(https_engine.ping())
        self.assertTrue(pg_engine.ping())
        self.assertEqual(https_engine.metadata, pg_engine.metadata)
        self.assertEqual(https_engine.metadata["version"], self.base["version"])
        self.assertEqual(https_engine.source_catalog(["ASO"]), pg_engine.source_catalog(["ASO"]))
        health = https_engine.call("health")
        self.assertEqual(health["chunks"], len(self.data["chunks"]))
        self.assertEqual(health["windows"], len(self.data["metadata"]["windows"]))

        sample_text = self.data["chunks"][0]["text"]
        literal_term = sample_text.split()[0]
        self.assertEqual(
            https_engine.lexical(literal_term, limit=5, subject="ASO", exact=True),
            pg_engine.lexical(literal_term, limit=5, subject="ASO", exact=True),
        )
        self.assertEqual(
            https_engine.lexical(literal_term, limit=5, subject="ASO", exact=False),
            pg_engine.lexical(literal_term, limit=5, subject="ASO", exact=False),
        )
        vec = self.data["vectors"][0].tolist()
        self.assertEqual(
            https_engine.vector_candidates(vec, 5, "ASO", None, False),
            pg_engine.vector_candidates(vec, 5, "ASO", None, False),
        )
        cid = self.data["chunks"][0]["id"]
        self.assertEqual(https_engine.eligible(cid, subject="ASO"), pg_engine.eligible(cid, subject="ASO"))

        # Controles de versión, asignatura y límite
        st, body = self.reader_api.raw_rpc("asir_corpus_read", {"op": "catalog", "args": {"subjects": ["ASO"]}, "expected": "stale"})
        self.assertEqual(st, 400)
        self.assertEqual(body.get("message"), "corpus_version_changed")

        st, body = self.reader_api.raw_rpc("asir_corpus_read", {"op": "literal", "args": {"q": "x", "limit": 5}, "expected": self.base["version"]})
        self.assertEqual(st, 400)
        self.assertEqual(body.get("message"), "subject_required")

        st, body = self.reader_api.raw_rpc("asir_corpus_read", {"op": "literal", "args": {"q": "x", "subject": "ASO", "limit": 101}, "expected": self.base["version"]})
        self.assertEqual(st, 400)
        self.assertEqual(body.get("message"), "invalid_limit")

    def test_delta_publish_replay_resolve_and_rollback(self):
        import numpy as np
        from scripts.rag_publish import checks, verify
        pub = HTTPSPublisher(self.writer_api)
        self.assertIsNone(pub.operation("op-missing"))
        self.assertEqual(pub.resolve("op-missing", self.base, self.base)["status"], "not_applied")

        # Construir versión nueva con ADD + UPDATE_METADATA + REMOVE
        data2 = copy.deepcopy(self.data)
        data2["chunks"][0]["citations"][0]["source"]["title"] = "Manual actualizado HTTPS"
        new_chunk = copy.deepcopy(data2["chunks"][0])
        new_chunk["text"] = "Contenido nuevo publicado integramente por API HTTPS poscuantica"
        new_chunk["text_sha256"] = hashlib.sha256(new_chunk["text"].encode()).hexdigest()
        new_chunk["characters"] = len(new_chunk["text"])
        new_chunk["id"] = "chunk:" + new_chunk["text_sha256"]
        new_chunk["citations"][0]["segments"][0]["end"] = len(new_chunk["text"])
        new_src = new_chunk["citations"][0]["source"]
        new_src["sha256"] = hashlib.sha256(b"new-https-src").hexdigest()
        new_src["url"] = "https://moodle.example.invalid/mod/resource/view.php?id=999"
        new_src["title"] = "Nuevo documento HTTPS"
        self.resource_map[new_src["url"]] = "moodle:999"
        data2["chunks"].append(new_chunk)
        new_vec = np.linspace(0.01, 0.384, 384, dtype=np.float32)
        new_vec = new_vec / np.linalg.norm(new_vec)
        new_vec[0] = np.float32(-0.0)
        data2["vectors"] = np.vstack([data2["vectors"], new_vec.reshape(1, -1)])
        data2["metadata"]["windows"].append({
            "chunk_id": new_chunk["id"], "char_start": 0, "char_end": len(new_chunk["text"]), "tokens": 9,
        })
        # Eliminar el segundo chunk original para probar REMOVE completo
        removed_id = data2["chunks"][1]["id"]
        removed_idx = [i for i, w in enumerate(data2["metadata"]["windows"]) if w["chunk_id"] == removed_id]
        keep_idx = [i for i in range(len(data2["metadata"]["windows"])) if i not in removed_idx]
        data2["chunks"].pop(1)
        data2["metadata"]["windows"] = [data2["metadata"]["windows"][i] for i in keep_idx]
        data2["vectors"] = data2["vectors"][keep_idx]
        data2["metadata"]["vectors_sha256"] = hashlib.sha256(data2["vectors"].tobytes()).hexdigest()

        target = build_manifest(rehash_inputs(data2), self.resource_map)

        # Publicación HTTPS
        rec = pub.publish(self.base, target, "op-https-1", allow_anomaly=True)
        self.assertEqual(rec["operation_id"], "op-https-1")
        self.assertEqual(rec["target_version"], target["version"])
        self.assertEqual(rec["status"], "committed_pending_probe")
        self.assertEqual(checks(self.owner), target["checks"])
        verify(self.owner, target)
        self.assertEqual(self.owner.execute(
            "SELECT version FROM asir.rag_head WHERE id=1").fetchone()["version"],
            target["version"])

        # Lector ve inmediatamente la versión nueva y el texto nuevo
        https_engine = HttpsEngine(self.reader_api, "/tmp/unused")
        self.assertEqual(https_engine.metadata["version"], target["version"])
        hits = https_engine.lexical("poscuantica", limit=5, subject="ASO", exact=True)
        self.assertEqual([h["chunk_id"] for h in hits], [new_chunk["id"]])

        # Replay idempotente y resolve independiente
        replay = pub.publish(self.base, target, "op-https-1", allow_anomaly=True)
        self.assertEqual(replay["operation_id"], "op-https-1")
        resolved = pub.resolve("op-https-1", self.base, target)
        self.assertEqual(resolved["operation_id"], "op-https-1")
        self.assertEqual(pub.operation("op-https-1")["target_version"], target["version"])

        # CAS fallido si se intenta publicar desde base obsoleta con nuevo oid
        with self.assertRaisesRegex(PublishError, "base_compare_and_swap_failed"):
            pub.publish(self.base, target, "op-https-stale", allow_anomaly=True)

        # Conflicto de lote en stage (mismo oid/kind/key con distinto payload)
        stage_args = {**pub.versions(target, self.base), "rows": [{"kind": "sources", "key": "k1", "old_hash": None, "payload": {"a": 1}}]}
        pub.request("stage", "op-conflict", stage_args)
        conflict_args = {**pub.versions(target, self.base), "rows": [{"kind": "sources", "key": "k1", "old_hash": None, "payload": {"a": 2}}]}
        with self.assertRaisesRegex(PublishError, "conflicting_batch"):
            pub.request("stage", "op-conflict", conflict_args)

        # Rollback (delta inverso target -> base) restaura exactamente el estado inicial
        rb = pub.publish(target, self.base, "op-https-rb", allow_anomaly=True)
        self.assertEqual(rb["target_version"], self.base["version"])
        self.assertEqual(checks(self.owner), self.base["checks"])
        verify(self.owner, self.base)
        self.assertEqual(self.owner.execute(
            "SELECT version FROM asir.rag_head WHERE id=1").fetchone()["version"],
            self.base["version"])
        with https_engine.request():
            self.assertEqual(https_engine.metadata["version"], self.base["version"])
            self.assertEqual(https_engine.lexical("poscuantica", limit=5, subject="ASO", exact=True), [])

        # Paridad bit a bit de asir_api.checks() (vectors en SQL puro) frente a rag_publish.checks()
        api_checks = self.owner.execute("SELECT asir_api.checks() AS c").fetchone()["c"]
        self.assertEqual(api_checks, checks(self.owner))
        self.assertEqual(api_checks, self.base["checks"])

        # Integridad server-side de input_sha256: todas las ventanas coinciden y un INSERT manipulado se corrige en el trigger
        mismatches = self.owner.execute("""
            SELECT count(*) AS n FROM asir.embedding_windows w
            WHERE w.input_sha256 IS DISTINCT FROM asir.window_input_sha256(w.chunk_id, w.char_start, w.char_end)
        """).fetchone()["n"]
        self.assertEqual(mismatches, 0)
        sample_chunk = self.data["chunks"][0]["id"]
        with self.owner.transaction():
            row = self.owner.execute("""
                INSERT INTO asir.embedding_windows(id, chunk_id, ordinal, char_start, char_end, tokens, embedding, input_sha256)
                VALUES (999999, %s, 99, 0, 10, 3, %s::extensions.vector, %s)
                RETURNING input_sha256, asir.window_input_sha256(chunk_id, char_start, char_end) AS expected
            """, (sample_chunk, "[" + ",".join(["0.0"] * 384) + "]", "f" * 64)).fetchone()
            self.assertEqual(row["input_sha256"], row["expected"])
            self.assertNotEqual(row["input_sha256"], "f" * 64)
            self.owner.execute("DELETE FROM asir.embedding_windows WHERE id = 999999")

        # Migración de embedding context vía HTTPS refresca input_sha256 server-side y pasa checks()
        data_ctx = copy.deepcopy(self.data)
        data_ctx["metadata"]["context"] = "stable-subject-section-title-v2"
        target_ctx = build_manifest(rehash_inputs(data_ctx), self.resource_map)
        ctx_rec = pub.publish(self.base, target_ctx, "op-https-ctx", allow_anomaly=True)
        self.assertEqual(ctx_rec["target_version"], target_ctx["version"])
        self.assertEqual(self.owner.execute("SELECT asir_api.checks() AS c").fetchone()["c"], target_ctx["checks"])
