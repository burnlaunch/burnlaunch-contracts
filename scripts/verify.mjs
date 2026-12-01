// Compares the code you just built with the code on Elysium. Run `forge build` first. Node 18+.
// Constructor-set values (immutables) and the compiler's metadata trailer are left out of the comparison.
import fs from 'node:fs';
const d = JSON.parse(fs.readFileSync('deployments/elysium.json')), rpc = async (method, params) => { const j = await (await fetch(process.env.RPC || d.rpc, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }) })).json(); if (!j.result) throw new Error(JSON.stringify(j.error)); return j.result; };
const body = (hex, refs) => { let b = Buffer.from(hex.slice(2), 'hex'); b = Buffer.from(b.subarray(0, b.length - 2 - b.readUInt16BE(b.length - 2))); for (const r of Object.values(refs || {}).flat()) b.fill(0, r.start, r.start + r.length); return b; };
let bad = 0;
for (const [name, at] of Object.entries(d.contracts)) { const a = JSON.parse(fs.readFileSync(`out/${name}.sol/${name}.json`)).deployedBytecode, live = await rpc('eth_getCode', [at, 'latest']); const ok = live.length > 2 && body(live, a.immutableReferences).equals(body(a.object, a.immutableReferences)); if (!ok) bad++; console.log(ok ? 'match   ' : 'MISMATCH', name, at); }
const slot = await rpc('eth_getStorageAt', [d.factoryProxy, '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc', 'latest']), same = '0x' + slot.slice(26) === d.contracts.LaunchFactory.toLowerCase(); if (!same) bad++; console.log(same ? 'match   ' : 'MISMATCH', 'factory proxy points at LaunchFactory'); process.exit(bad ? 1 : 0);
