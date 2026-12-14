# Actual Compute contracts

The on-chain part of [Actual Compute](https://actualcompute.fun): groups co-own expert AI models trained on their
data, and every paid question is split on Robinhood Chain.

`src/ActualCompute.sol`:
- **Models:** a creator registers a model (base model, price per question in ETH or an allowed ERC-20, or free,
  join policy, and the vault that trains and serves it).
- **Groups:** people apply with a note. Open models accept everyone; otherwise the model's vault or the creator
  decides, and the creator can accept someone who was rejected.
- **Rounds:** an approved vault signs each training round (EIP-712). Shares are minted to members by how much their
  data improved the model on a hidden test.
- **Payments:** `payForQuery` takes the price; 95% goes to the owners by share (reward-per-share accumulator) and 5%
  to the platform. Free models take no fee. Owners `withdraw` any time.

Testnet deployment (Robinhood Chain testnet, chain id 46630): `0x9B0EBA825f4da9C7A892B538F2d002dB22eaDc0f`.
Not audited yet.

```bash
git clone --recurse-submodules https://github.com/haileymarshall/actualcompute-contracts
forge test    # 30 tests, incl. fuzz tests that payouts never exceed what was paid in
```

Dependencies: OpenZeppelin Contracts v5.1.0 and forge-std v1.18.0 (git submodules in `lib/`).
