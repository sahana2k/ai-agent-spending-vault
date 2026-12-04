"""web3.py adapter: deployment, owner actions, agent payments and error decoding.

Works with web3.py v6 and v7 against a local Anvil node (unlocked test accounts).
Artifacts are read from Foundry's `out/` folder after `forge build`; if that folder
does not exist yet, the pre-built ABI + bytecode in `abi/` are used instead.
"""
from __future__ import annotations

import json
import re
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

from web3 import Web3

ROOT = Path(__file__).resolve().parent.parent
DEPLOYMENT_FILE = ROOT / "deployment.json"
DASHBOARD_DEPLOYMENT_FILE = ROOT / "dashboard" / "public" / "deployment.json"
DEFAULT_RPC = "http://127.0.0.1:8545"

# Anvil's well-known TEST-ONLY accounts (mnemonic "test test ... junk").
# Never send real funds to these keys.
ANVIL_KEYS = [
    "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",  # 0 owner
    "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",  # 1 agent
    "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",  # 2 FreshMart
    "0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6",  # 3 GreenGrocer
    "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a",  # 4 CornerStore
    "0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba",  # 5 attacker / ShadyDeals
]


def load_artifact(name: str) -> Dict[str, Any]:
    """Return {'abi': [...], 'bytecode': '0x...'} for a contract."""
    forge = ROOT / "out" / f"{name}.sol" / f"{name}.json"
    if forge.exists():
        data = json.loads(forge.read_text())
        bc = data["bytecode"]["object"] if isinstance(data["bytecode"], dict) else data["bytecode"]
        return {"abi": data["abi"], "bytecode": bc}
    return json.loads((ROOT / "abi" / f"{name}.json").read_text())


class VaultRevert(Exception):
    """A transaction the vault rejected, with the decoded custom-error name."""

    def __init__(self, name: str, raw: str = ""):
        super().__init__(name)
        self.name = name
        self.raw = raw


class Chain:
    def __init__(self, rpc: str = DEFAULT_RPC):
        self.w3 = Web3(Web3.HTTPProvider(rpc))
        if not self.w3.is_connected():
            raise SystemExit(f"Cannot reach {rpc}. Start a local chain first:  anvil")
        self.rpc = rpc
        self.accounts = [Web3.to_checksum_address(a) for a in self.w3.eth.accounts]
        self.vault_art = load_artifact("AgentSpendingVault")
        self.token_art = load_artifact("MockToken")
        self._errors = self._error_table(self.vault_art["abi"])
        self.vault = None
        self.token = None

    # ------------------------------------------------------------------ setup
    @staticmethod
    def _error_table(abi: List[dict]) -> Dict[str, str]:
        table = {}
        for e in abi:
            if e.get("type") == "error":
                sig = f"{e['name']}({','.join(i['type'] for i in e['inputs'])})"
                table[Web3.keccak(text=sig)[:4].hex().replace("0x", "")] = e["name"]
        return table

    def attach(self, deployment: Optional[dict] = None) -> dict:
        deployment = deployment or json.loads(DEPLOYMENT_FILE.read_text())
        self.vault = self.w3.eth.contract(address=deployment["vault"], abi=self.vault_art["abi"])
        self.token = self.w3.eth.contract(address=deployment["token"], abi=self.token_art["abi"])
        return deployment

    def deploy(self, owner: str) -> None:
        tok = self.w3.eth.contract(abi=self.token_art["abi"], bytecode=self.token_art["bytecode"])
        r = self.wait(tok.constructor().transact({"from": owner}))
        self.token = self.w3.eth.contract(address=r.contractAddress, abi=self.token_art["abi"])
        v = self.w3.eth.contract(abi=self.vault_art["abi"], bytecode=self.vault_art["bytecode"])
        r = self.wait(v.constructor(self.token.address).transact({"from": owner}))
        self.vault = self.w3.eth.contract(address=r.contractAddress, abi=self.vault_art["abi"])

    # ------------------------------------------------------------------ tx helpers
    def wait(self, tx_hash):
        return self.w3.eth.wait_for_transaction_receipt(tx_hash)

    def decode_error(self, exc: Exception) -> str:
        """Find a 4-byte custom-error selector anywhere in the exception and name it."""
        blobs = [str(getattr(exc, "data", "") or "")] + [str(a) for a in getattr(exc, "args", [])] + [str(exc)]
        for blob in blobs:
            for hx in re.findall(r"0x([0-9a-fA-F]{8})", blob):
                name = self._errors.get(hx.lower())
                if name:
                    return name
        # Plain revert strings, e.g. "execution reverted: ERC20: insufficient allowance"
        m = re.search(r"execution reverted:?\s*([^'\")]+)", str(exc))
        return m.group(1).strip() if m else str(exc)[:120]

    def send(self, fn, sender: str, force_onchain: bool = False):
        """Simulate first (to get the revert reason), then send.

        If force_onchain is True, a rejected call is still broadcast with a fixed gas
        limit so the audience can see a *mined* failed transaction (status 0)."""
        try:
            fn.call({"from": sender})
        except Exception as exc:  # noqa: BLE001 - web3 raises several error types
            name = self.decode_error(exc)
            receipt = None
            if force_onchain:
                receipt = self.wait(fn.transact({"from": sender, "gas": 300_000}))
            err = VaultRevert(name)
            err.receipt = receipt
            raise err
        return self.wait(fn.transact({"from": sender}))

    # ------------------------------------------------------------------ reads
    def now(self) -> int:
        return self.w3.eth.get_block("latest")["timestamp"]

    def grant(self) -> dict:
        g = self.vault.functions.getCurrentGrant().call()
        keys = ["agent", "budget", "remainingBudget", "perPaymentLimit", "expiresAt", "active", "revoked"]
        out = dict(zip(keys, g))
        out["grantId"] = self.vault.functions.currentGrantId().call()
        out["merchants"] = self.vault.functions.getMerchants().call()
        out["isActive"] = self.vault.functions.isPermissionActive().call()
        return out

    def balance(self, who: str) -> int:
        return self.token.functions.balanceOf(who).call()

    def events(self, name: str, from_block: int = 0) -> List[dict]:
        """Decode vault events (raw get_logs keeps this compatible with web3 v6 and v7)."""
        ev = getattr(self.vault.events, name)()
        logs = self.w3.eth.get_logs({"fromBlock": from_block, "toBlock": "latest", "address": self.vault.address})
        out = []
        for lg in logs:
            try:
                out.append(ev.process_log(lg))
            except Exception:  # noqa: BLE001 - log belongs to another event type
                continue
        return out

    # ------------------------------------------------------------------ actions
    def advance_time(self, seconds: int) -> None:
        """Anvil-only: jump the chain clock (used to demo expiry)."""
        self.w3.provider.make_request("evm_increaseTime", [seconds])
        self.w3.provider.make_request("evm_mine", [])


def write_deployment(data: dict) -> None:
    text = json.dumps(data, indent=2)
    DEPLOYMENT_FILE.write_text(text)
    DASHBOARD_DEPLOYMENT_FILE.parent.mkdir(parents=True, exist_ok=True)
    DASHBOARD_DEPLOYMENT_FILE.write_text(text)


def tokens(n: float | int | str) -> int:
    from decimal import Decimal
    return int(Decimal(str(n)) * 10**18)


def human(units: int) -> str:
    from decimal import Decimal
    return f"{Decimal(units) / 10**18:.2f}"


def pause(seconds: float) -> None:
    time.sleep(seconds)
