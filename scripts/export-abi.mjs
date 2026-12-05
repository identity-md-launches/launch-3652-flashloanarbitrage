import { execFileSync } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
mkdirSync('docs/abi', { recursive: true });
const abi = JSON.parse(execFileSync('forge', ['inspect', 'FlashLoanArbitrage', 'abi', '--json'], { encoding: 'utf8' }));
writeFileSync('docs/abi/FlashLoanArbitrage.json', `${JSON.stringify(abi, null, 2)}\n`);
