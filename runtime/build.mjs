// Minifies the browser runtime (the .js files beside this one) into priv/runtime, which is what pages get.
// Only for changing the runtime: `npm install && node runtime/build.mjs`, then commit both.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { minify } from 'terser';

const here = dirname(fileURLToPath(import.meta.url));
const dist = join(here, '../priv/runtime');
const FILES = ['lyn', 'nav', 'hmr', 'blocks', 'components', 'context', 'live', 'call', 'server'];
const SERVED = new Set(['lyn', 'nav', 'hmr']);
const OPTIONS = { ecma: 2020, compress: { passes: 2 }, mangle: true, format: { comments: false } };
const banner = (name) => `/*! Lyn-Gleam runtime${name === 'lyn' ? '' : ': ' + name} | MIT (source: runtime/${name}.js) */\n`;

mkdirSync(dist, { recursive: true });
const sources = {};
for (const name of FILES) {
  const source = readFileSync(join(here, name + '.js'), 'utf8');
  sources[name + '.js'] = createHash('sha256').update(source).digest('hex');
  const { code } = await minify(source, OPTIONS);
  writeFileSync(join(dist, name + '.js'), (SERVED.has(name) ? banner(name) : '') + code + '\n');
  console.log(`${name}.js ${source.length} -> ${code.length} bytes`);
}
// A hash of every source, so that a test can tell when the built files are older
writeFileSync(join(dist, 'manifest.json'), JSON.stringify({ sources }, null, 2) + '\n');
