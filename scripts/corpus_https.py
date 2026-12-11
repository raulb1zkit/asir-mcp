"""Cliente de las RPC privadas del corpus, con TLS híbrido obligatorio."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time

try:
    from .postgres_search import PostgresEngine, PostgresRetriever
    from .search_material import SearchFailure
    from .supabase_db import PROJECT_REF, _regular_private_file, vector_literal
except ImportError:
    from postgres_search import PostgresEngine, PostgresRetriever
    from search_material import SearchFailure
    from supabase_db import PROJECT_REF, _regular_private_file, vector_literal


class CorpusAPIError(RuntimeError):
    def __init__(self, status, code=None, message=None):
        self.status = int(status)
        self.code = code
        self.api_message = message
        detail = f"corpus_api_http_{self.status}"
        if message:
            detail = f"{detail}:{message}"
        super().__init__(detail)


def _safe_error_detail(body):
    try:
        parsed = json.loads(body)
    except ValueError:
        return None, None
    if not isinstance(parsed, dict):
        return None, None
    code = parsed.get("code")
    message = parsed.get("message")
    if not isinstance(code, str) or len(code) > 64:
        code = None
    if not isinstance(message, str) or len(message) > 80 or not message.replace("_", "").replace("-", "").isalnum():
        message = None
    return code, message


def _private_temp_dir():
    return "/dev/shm" if os.path.isdir("/dev/shm") and os.access("/dev/shm", os.W_OK) else None


class CorpusAPI:
    def __init__(self, path, purpose):
        _regular_private_file(path)
        self.config = json.loads(Path(path).read_text())
        project_ref = self.config.get("project_ref")
        if (
            not isinstance(project_ref, str) or not PROJECT_REF.fullmatch(project_ref)
            or self.config.get("purpose") != purpose
            or not isinstance(self.config.get("publishable_key"), str)
            or not self.config["publishable_key"].startswith("sb_publishable_")
            or not isinstance(self.config.get("email"), str)
            or not isinstance(self.config.get("password"), str)
        ):
            raise ValueError("invalid_corpus_api_identity")
        self.origin = f"https://{project_ref}.supabase.co"
        self.token = ""
        self.expires = 0.0
        self.lock = threading.Lock()

    def post(self, path, data, token="", timeout=40):
        headers = ["apikey: " + self.config["publishable_key"]]
        if token:
            headers.append("Authorization: Bearer " + token)
        if any("\r" in h or "\n" in h for h in headers):
            raise ValueError("invalid_corpus_api_headers")
        with tempfile.NamedTemporaryFile(mode="w", dir=_private_temp_dir()) as f:
            f.write("\n".join(headers) + "\n")
            f.flush()
            resp = subprocess.run(
                ["curl", "-q", "--silent", "--show-error", "--noproxy", "*", "--proto", "=https",
                 "--tlsv1.3", "--tls-max", "1.3", "--curves", "X25519MLKEM768", "--max-time",
                 str(timeout), "--header", "@" + f.name, "--header", "Content-Type: application/json",
                 "--data-binary", "@-", "--write-out", "\n%{http_code}", self.origin + path],
                input=json.dumps(data, allow_nan=False, separators=(",", ":")), text=True,
                capture_output=True, check=True,
            )
        body, status = resp.stdout.rsplit("\n", 1)
        if status != "200":
            code, message = _safe_error_detail(body)
            raise CorpusAPIError(status, code=code, message=message)
        return json.loads(body) if body.strip() else None

    def _access_token(self, *, force_refresh=False):
        with self.lock:
            if force_refresh or time.monotonic() >= self.expires or not self.token:
                login = self.post(
                    "/auth/v1/token?grant_type=password",
                    {k: self.config[k] for k in ("email", "password")},
                )
                self.token = login["access_token"]
                self.expires = time.monotonic() + max(0, login["expires_in"] - 60)
            return self.token

    def rpc(self, name, args, timeout=40):
        token = self._access_token()
        try:
            return self.post("/rest/v1/rpc/" + name, args, token, timeout)
        except CorpusAPIError as exc:
            if exc.status != 401:
                raise
            token = self._access_token(force_refresh=True)
            return self.post("/rest/v1/rpc/" + name, args, token, timeout)


class HttpsEngine(PostgresEngine):
    def __init__(self, api, model_dir):
        self.api = api
        self.model_dir = Path(model_dir)
        self.encoder = None
        self.metadata = self.call("metadata")

    def call(self, op, **args):
        return self.api.rpc(
            "asir_corpus_read",
            {
                "op": op,
                "args": args,
                "expected": None if op in ("metadata", "health") else self.metadata["version"],
            },
        )

    @contextmanager
    def request(self):
        new = self.call("metadata")
        if new["model_fingerprint"] != self.metadata["model_fingerprint"] or new["dimensions"] != self.metadata["dimensions"]:
            self.encoder = None
        self.metadata = new
        yield

    def close(self):
        pass

    def ping(self):
        return bool(self.call("health"))

    def source_catalog(self, subjects):
        return self.call("catalog", subjects=sorted(subjects))

    def _chunk_rows(self, ids=None, subject=None, section=None, native_only=False):
        if ids is None or subject is None:
            raise SearchFailure("subject_required")
        ids = list(ids)
        if not ids:
            return {}
        return self.group_rows(self.call("chunks", ids=ids, subject=subject, section=section, native=native_only))

    def literal_candidates(self, query, limit, subject, section, native_only):
        return self.call("literal", q=query, limit=limit, subject=subject, section=section, native=native_only)

    def fts_candidates(self, expression, limit, subject, section, native_only):
        return self.call("fts", q=expression, limit=limit, subject=subject, section=section, native=native_only)

    def vector_candidates(self, vector, limit, subject, section, native_only):
        return self.call("vector", q=vector_literal(vector), limit=limit, subject=subject, section=section, native=native_only)


class HttpsRetriever(PostgresRetriever):
    def __init__(self, api, model_dir):
        self.model_dir = Path(model_dir)
        self.engine = HttpsEngine(api, model_dir)
