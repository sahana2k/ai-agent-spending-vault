# Python agent and merchant simulator

Requires a running `anvil` and `pip install -r agent/requirements.txt` (web3.py 6 or 7).

| Command | Role | What it shows |
|---|---|---|
| `python -m agent.deploy` | owner | deploy token + vault, fund 100, grant 100/30/24 h to 3 stores |
| `python -m agent.agent [--dry-run]` | agent | plan from 3 catalogs, cheapest approved offer, split ≤ cap, pay |
| `python -m agent.merchant [--id freshmart]` | merchants | verify receipt status + ERC-20 Transfer log + balance |
| `python -m agent.owner status|revoke|withdraw N|fund N|grant|expire|sign-grant|cancel-nonce N` | owner | lifecycle + EIP-712 demo |
| `pytest agent/tests` | – | 8 planner unit tests (no chain needed) |

The planner (`planner.py`) is pure Python and deterministic: request ids are a hash of
(vault, grant, merchant, order), so re-running the agent after a crash produces the same ids
and the vault's `DuplicateRequest` check makes retries idempotent.
