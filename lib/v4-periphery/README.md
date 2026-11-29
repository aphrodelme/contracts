# Vendored dependencies

The OpenZeppelin Contracts and Permit2 files under `lib/v4-periphery/lib/` are verbatim copies of the ones the deployed
contracts were compiled with: Uniswap v4-periphery at commit `c6e4754d`, with its nested v4-core (OpenZeppelin Contracts)
and Permit2. They keep the paths the deployed metadata names, so `script/reproduce.mjs` can rebuild the bytecode
exactly. Each file keeps its own license header (MIT).
