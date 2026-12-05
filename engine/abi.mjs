import { readFileSync } from 'node:fs';
import { AbiCoder, Interface } from './vendor/ethers.js';

export const arb = new Interface(JSON.parse(readFileSync(new URL('../docs/abi/FlashLoanArbitrage.json', import.meta.url))));
export const coder = AbiCoder.defaultAbiCoder();
export const tokenAbi = new Interface([
  'function balanceOf(address) view returns (uint256)',
  'function decimals() view returns (uint8)',
  'function symbol() view returns (string)',
]);
export const v2Abi = new Interface([
  'function token0() view returns (address)', 'function token1() view returns (address)',
  'function getReserves() view returns (uint112,uint112,uint32)',
]);
export const routerAbi = new Interface(['function factory() view returns (address)']);
export const factoryAbi = new Interface([
  'function getPair(address,address) view returns (address)',
  'function getPool(address,address,uint24) view returns (address)',
]);
export const v3PoolAbi = new Interface([
  'function token0() view returns (address)', 'function token1() view returns (address)',
  'function fee() view returns (uint24)', 'function liquidity() view returns (uint128)',
  'function slot0() view returns (uint160,int24,uint16,uint16,uint16,uint8,bool)',
]);
export const v3Quoter = new Interface([
  'function quoteExactInputSingle((address tokenIn,address tokenOut,uint256 amountIn,uint24 fee,uint160 sqrtPriceLimitX96)) returns (uint256,uint160,uint32,uint256)',
  'function quoteExactOutputSingle((address tokenIn,address tokenOut,uint256 amount,uint24 fee,uint160 sqrtPriceLimitX96)) returns (uint256,uint160,uint32,uint256)',
]);
export const poolKeyType = 'tuple(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks)';
export const v4Quoter = new Interface([
  `function quoteExactInputSingle((${poolKeyType} poolKey,bool zeroForOne,uint128 exactAmount,bytes hookData)) returns (uint256,uint256)`,
  `function quoteExactOutputSingle((${poolKeyType} poolKey,bool zeroForOne,uint128 exactAmount,bytes hookData)) returns (uint256,uint256)`,
]);
export const lenderAbi = new Interface([
  'function FLASHLOAN_PREMIUM_TOTAL() view returns (uint128)',
  'function getProtocolFeesCollector() view returns (address)',
  'function getFlashLoanFeePercentage() view returns (uint256)',
]);
