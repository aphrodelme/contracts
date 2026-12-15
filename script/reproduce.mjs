#!/usr/bin/env node
// Rebuilds every Aphrodel contract deployed on Robinhood Chain (chain 4663) from the sources in this repository and
// checks the result against the chain.
//
//   node script/reproduce.mjs                 compile and compare with the code at each address
//   node script/reproduce.mjs --offline       compile and compare the metadata only
//
// Each file in deployed/ is the compiler metadata of one deployed contract, exactly as the bytecode's CBOR tail
// commits to it (IPFS hash). The script feeds solc 0.8.38 the sources that metadata names, read from this
// repository, with the metadata's own settings, then checks that
//   1. the compiler emits the same metadata, byte for byte, so every source file here is the one deployed, and
//   2. the runtime bytecode equals the code on chain, apart from the immutable values set at construction.
//
// solc 0.8.38 is found at $SOLC, then in Foundry's and svm's usual folders. RPC: $ROBINHOOD_RPC_URL or the public one.
// No dependencies beyond Node 18.
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const OFFLINE = process.argv.includes("--offline");
const RPC = process.env.ROBINHOOD_RPC_URL ?? "https://rpc.mainnet.chain.robinhood.com";
const DEPLOYMENTS = JSON.parse(readFileSync(join(ROOT, "deployed/addresses.json"), "utf8"));

function findSolc() {
  const candidates = [
    process.env.SOLC,
    join(homedir(), ".svm/0.8.38/solc-0.8.38"),
    join(homedir(), ".local/share/svm/0.8.38/solc-0.8.38"),
    join(homedir(), ".foundry/svm/0.8.38/solc-0.8.38"),
  ].filter(Boolean);
  const hit = candidates.find((p) => existsSync(p));
  if (!hit) throw new Error("solc 0.8.38 not found: set SOLC, or run `forge build` once so Foundry installs it");
  const version = execFileSync(hit, ["--version"], { encoding: "utf8" });
  if (!version.includes("0.8.38+commit.1835d247")) throw new Error(`${hit} is not solc 0.8.38+commit.1835d247`);
  return hit;
}

async function codeAt(address) {
  const r = await fetch(RPC, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getCode", params: [address, "latest"] }),
  });
  const body = await r.json();
  if (!body.result) throw new Error(`eth_getCode ${address}: ${JSON.stringify(body.error ?? body)}`);
  return body.result.slice(2);
}

/**
 * Zeroes, in both copies, what is set only at deployment: the immutable slots (32 bytes each, at the offsets the
 * compiler reports), the addresses of linked libraries (20 bytes each, placeholders in the compiler's output), and a
 * library's own address, which its runtime code pushes first (PUSH20, the guard against calls that are not delegate).
 */
function maskDeployTime(a, b, immutableRefs, linkRefs) {
  const x = Buffer.from(a.replace(/__\$[0-9a-f]{34}\$__/g, "0".repeat(40)), "hex");
  const y = Buffer.from(b, "hex");
  const spans = [...Object.values(immutableRefs ?? {}).flat(), ...Object.values(linkRefs ?? {}).flatMap((libs) => Object.values(libs).flat())];
  if (x[0] === 0x73 && x.subarray(1, 21).every((v) => v === 0)) spans.push({ start: 1, length: 20 });
  for (const { start, length } of spans) {
    x.fill(0, start, start + length);
    if (y.length >= start + length) y.fill(0, start, start + length);
  }
  return [x, y];
}

const solc = findSolc();
let failed = 0;
for (const file of readdirSync(join(ROOT, "deployed")).filter((f) => f.endsWith(".metadata.json")).sort()) {
  const rawMetadata = readFileSync(join(ROOT, "deployed", file), "utf8");
  const meta = JSON.parse(rawMetadata);
  const [[targetPath, contract]] = Object.entries(meta.settings.compilationTarget);
  const { compilationTarget: _target, ...settings } = meta.settings;
  const sources = Object.fromEntries(Object.keys(meta.sources).map((p) => [p, { content: readFileSync(join(ROOT, p), "utf8") }]));
  const input = {
    language: meta.language,
    sources,
    settings: { ...settings, outputSelection: { [targetPath]: { [contract]: ["metadata", "evm.deployedBytecode.object", "evm.deployedBytecode.immutableReferences", "evm.deployedBytecode.linkReferences"] } } },
  };
  const out = JSON.parse(execFileSync(solc, ["--standard-json"], { input: JSON.stringify(input), encoding: "utf8", maxBuffer: 1 << 28 }));
  const errors = (out.errors ?? []).filter((e) => e.severity === "error");
  if (errors.length) throw new Error(`${contract}: ${errors.map((e) => e.formattedMessage).join("\n")}`);
  const built = out.contracts[targetPath][contract];
  const sameMetadata = built.metadata === rawMetadata;
  const lines = [`${sameMetadata ? "same metadata " : "OTHER METADATA"}  ${contract} (${targetPath}, ${Object.keys(meta.sources).length} sources)`];
  let ok = sameMetadata;
  if (!OFFLINE) {
    for (const address of DEPLOYMENTS[contract] ?? []) {
      const onChain = await codeAt(address);
      const [x, y] = maskDeployTime(built.evm.deployedBytecode.object, onChain, built.evm.deployedBytecode.immutableReferences, built.evm.deployedBytecode.linkReferences);
      const same = x.length === y.length && x.equals(y);
      ok &&= same;
      lines.push(`    ${same ? "same code " : "OTHER CODE"}  ${address}  ${y.length} bytes`);
    }
  }
  if (!ok) failed++;
  console.log(lines.join("\n"));
}
console.log(failed ? `\n${failed} contract(s) differ` : "\nEvery deployed contract rebuilds from this repository.");
process.exit(failed ? 1 : 0);
