"""Publicación de deltas por lotes HTTPS con commit y resolución independientes."""
import json
import struct

try:
    from .corpus_https import CorpusAPIError
    from .rag_versions import digest, plan
    from .rag_publish import PublishError
except ImportError:
    from corpus_https import CorpusAPIError
    from rag_versions import digest, plan
    from rag_publish import PublishError

DETERMINISTIC_API_ERRORS = frozenset({
    "invalid_operation_id",
    "invalid_delta",
    "operation_id_reused",
    "invalid_batch",
    "conflicting_batch",
    "base_compare_and_swap_failed",
    "remote_state_mismatch",
    "incomplete_delta",
    "ambiguous_delta",
    "chunk_still_referenced",
    "corpus_identity_denied",
})


def changes(base, target, delta):
    affected = set()
    for kind, actions in delta["actions"].items():
        if kind == "config":
            continue
        for action in ("ADD", "REMOVE", "UPDATE_METADATA"):
            for key in actions[action]:
                old = base["rows"][kind].get(key)
                new = target["rows"][kind].get(key)
                value = new
                if kind in ("references", "vectors"):
                    if new:
                        affected.add(new["chunk_id"])
                    if old and kind == "references":
                        affected.add(old["chunk_id"])
                if new and kind == "vectors":
                    raw = bytes.fromhex(new["vector_hex"])
                    vector = struct.unpack(f">{len(raw)//4}f", raw)
                    value = {k: new[k] for k in ("chunk_id", "char_start", "char_end", "tokens")}
                    value["embedding"] = "[" + ",".join(repr(x) for x in vector) + "]"
                yield {"kind": kind, "key": key, "old_hash": digest(old) if old else None, "payload": value}
    if target["rows"]["config"]["embedding"]["context"] == "subject-section-title":
        for v in target["rows"]["vectors"].values():
            if v["chunk_id"] in affected:
                affected.remove(v["chunk_id"])
                yield {"kind": "prefix", "key": v["chunk_id"], "payload": {
                    k: v[k] for k in ("input_sha256", "char_start", "char_end")}}


class HTTPSPublisher:
    def __init__(self, api):
        self.api = api

    def request(self, op, oid, args):
        try:
            return self.api.rpc("asir_corpus_delta", {"op": op, "oid": oid, "args": args}, timeout=240)
        except CorpusAPIError as exc:
            if exc.api_message in DETERMINISTIC_API_ERRORS:
                raise PublishError(exc.api_message) from None
            raise

    def operation(self, oid):
        return self.request("operation", oid, {})

    @staticmethod
    def versions(base, target):
        return {"base": base["version"], "target": target["version"],
                "base_checks": base["checks"], "target_checks": target["checks"]}

    def resolve(self, oid, base, target):
        return self.request("resolve", oid, self.versions(base, target))

    def publish(self, base, target, oid, *, allow_anomaly=False):
        if not isinstance(oid, str) or not 1 <= len(oid) <= 128:
            raise PublishError("invalid_operation_id")
        if not base:
            raise PublishError("bootstrap_required")
        delta = plan(base, target)
        if delta["blocked"] and not allow_anomaly:
            raise PublishError("anomalous_plan")
        args = self.versions(base, target)
        batch, size, count = [], 0, 0
        for row in changes(base, target, delta):
            length = len(json.dumps(row, ensure_ascii=True, separators=(",", ":")).encode())
            if batch and size + length > 512 * 1024:
                self.request("stage", oid, {**args, "rows": batch})
                batch, size = [], 0
            batch.append(row)
            size += length
            count += 1
        if batch:
            self.request("stage", oid, {**args, "rows": batch})
        return self.request("commit", oid, {**args, "count": count, "config": target["rows"]["config"]})
