#!/usr/bin/env bash
# End-to-end demo. Start `anvil` in another terminal first.
set -euo pipefail
cd "$(dirname "$0")/.."
step() { printf "\n\033[1;34m==> %s\033[0m\n" "$*"; read -r -p "    (press Enter) " _ || true; }

step "1. Owner deploys vault, funds 100 SHOP, grants agent 100 budget / 30 cap / 24 h / 3 stores"
python -m agent.deploy
step "2. Agent plans the weekly groceries and pays through the vault"
python -m agent.agent
step "3. Merchants independently verify their payments on-chain"
python -m agent.merchant
step "4. Inspect the remaining budget and grant status"
python -m agent.owner status
step "5. Owner revokes; the agent can no longer pay"
python -m agent.owner revoke
python -m agent.agent
step "6. Owner signs a new grant off-chain (EIP-712); agent relays it; replay is blocked"
python -m agent.owner sign-grant --budget 60 --limit 20 --hours 2 --nonce 1
step "7. Advance the local clock past expiry and inspect the grant"
python -m agent.owner expire
python -m agent.owner status
step "8. Owner withdraws what is left"
python -m agent.owner withdraw "$(python - <<'PY'
from agent.chain import Chain, human
c = Chain(); d = c.attach(); print(human(c.balance(d["vault"])))
PY
)"
