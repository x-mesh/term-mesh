"""Offline gates for relay-port runner receipts; never opens sockets or Serve."""

import re
import unittest
from typing import Any, Dict


def validate_relay_ports_receipt(receipt: Dict[str, Any], candidate_sha: str) -> None:
    if not re.fullmatch(r"[0-9a-f]{40,64}", candidate_sha):
        raise ValueError("invalid candidate SHA")
    if receipt.get("schema") != 1 or receipt.get("status") != "PASS":
        raise ValueError("missing successful receipt")
    if receipt.get("candidate_sha") != candidate_sha:
        raise ValueError("receipt belongs to a different candidate")
    if not receipt.get("execution_id") or receipt.get("test_count", 0) < 1:
        raise ValueError("receipt has no execution identity or executed tests")
    if receipt.get("cleanup") != "PASS":
        raise ValueError("fixture cleanup is incomplete")
    if receipt.get("serve_backend") != "stub":
        raise ValueError("share validation must use the stub backend")
    if receipt.get("real_serve_mutated") or receipt.get("production_daemon_used"):
        raise ValueError("receipt includes a forbidden production resource")
    topologies = receipt.get("owner_topologies")
    if not isinstance(topologies, dict) or not topologies.get("gui_owner") or not topologies.get("daemon_owner_negative"):
        raise ValueError("receipt omits an owner topology gate")


class RelayPortsReceiptTests(unittest.TestCase):
    def setUp(self) -> None:
        self.sha = "a" * 40
        self.receipt = {
            "schema": 1,
            "status": "PASS",
            "candidate_sha": self.sha,
            "execution_id": "offline-fixture-run",
            "test_count": 4,
            "cleanup": "PASS",
            "serve_backend": "stub",
            "real_serve_mutated": False,
            "production_daemon_used": False,
            "owner_topologies": {
                "gui_owner": True,
                "daemon_owner_negative": True,
            },
        }

    def test_accepts_only_complete_stub_fixture_receipt(self) -> None:
        validate_relay_ports_receipt(self.receipt, self.sha)

    def test_rejects_stale_candidate_and_missing_cleanup(self) -> None:
        with self.assertRaisesRegex(ValueError, "different candidate"):
            validate_relay_ports_receipt(self.receipt, "b" * 40)
        self.receipt["cleanup"] = "PENDING"
        with self.assertRaisesRegex(ValueError, "cleanup"):
            validate_relay_ports_receipt(self.receipt, self.sha)

    def test_rejects_real_serve_and_production_daemon(self) -> None:
        for field in ("real_serve_mutated", "production_daemon_used"):
            self.receipt[field] = True
            with self.assertRaisesRegex(ValueError, "forbidden production"):
                validate_relay_ports_receipt(self.receipt, self.sha)
            self.receipt[field] = False

    def test_rejects_zero_tests_or_missing_owner_path(self) -> None:
        self.receipt["test_count"] = 0
        with self.assertRaisesRegex(ValueError, "executed tests"):
            validate_relay_ports_receipt(self.receipt, self.sha)
        self.receipt["test_count"] = 4
        self.receipt["owner_topologies"]["daemon_owner_negative"] = False
        with self.assertRaisesRegex(ValueError, "owner topology"):
            validate_relay_ports_receipt(self.receipt, self.sha)


if __name__ == "__main__":
    unittest.main()
