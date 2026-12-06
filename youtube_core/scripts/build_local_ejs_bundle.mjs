import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

// Usage:
//   node build_local_ejs_bundle.mjs <yt-decoder-service/scripts> [ejsCorePath]
//
// <yt-decoder-service/scripts> supplies meriyah + astring UMD builds.
// The EJS solver core defaults to the vendored ejs 0.9.0 copy in this repo
// (scripts/vendor/yt.solver.core.js) so the bundle is reproducible without the
// mutable external checkout; pass a path to override.

const sourceRoot = process.argv[2];
if (!sourceRoot) {
  throw new Error('Usage: node build_local_ejs_bundle.mjs <yt-decoder-service/scripts> [ejsCorePath]');
}

const solverPath = process.argv[3]
  || path.resolve('youtube_core/scripts/vendor/yt.solver.core.js');

// Upstream ejs 0.9.0 integrity pin (yt-dlp jsc/_builtin/vendor/_info.py HASHES).
const EXPECTED_EJS_SHA3_512 =
  '740a88b77021cba4cedc1f165bed01975a6a4697708aca26f1e53ccb4a109b5880411d519947545e36fde2c44e8d038c2d301168786aadedbfc95b63d1471320';

const solverBytes = fs.readFileSync(solverPath);
const solverHash = crypto.createHash('sha3-512').update(solverBytes).digest('hex');
if (solverHash !== EXPECTED_EJS_SHA3_512) {
  throw new Error(
    `EJS core hash mismatch for ${solverPath}\n`
    + `  expected ${EXPECTED_EJS_SHA3_512}\n`
    + `  actual   ${solverHash}\n`
    + 'Refusing to generate a bundle from an unverified solver.');
}
if (solverBytes.includes('\r\n')) {
  throw new Error('EJS core must use LF line endings (upstream hash is computed over LF).');
}

let solver = solverBytes.toString('utf8');

// 1) Solver cache: the native layer decodes with {type:'preprocessed', player_id}
//    and no preprocessed_player, so main() must reuse solvers cached per player id.
//    Also expose real solver presence so the native prepare step can report
//    hasN/hasSig instead of assuming success.
const MAIN_ANCHOR = /(^|\n)([ \t]*)function main\(input\) \{/;
if (!MAIN_ANCHOR.test(solver)) {
  throw new Error('solver_core.js main() anchor not found');
}
solver = solver.replace(MAIN_ANCHOR, (_m, nl, indent) => {
  return `${nl}${indent}const preparedSolverCache = new Map();\n`
    + `${indent}globalThis.__ypSolverInfo = (playerId) => {\n`
    + `${indent}  const s = preparedSolverCache.get(playerId);\n`
    + `${indent}  return JSON.stringify({ hasN: !!(s && s.n), hasSig: !!(s && s.sig) });\n`
    + `${indent}};\n`
    + `${indent}function main(input) {`;
});

const SOLVERS_ANCHOR = /const solvers = getFromPrepared\(preprocessedPlayer\);/;
if (!SOLVERS_ANCHOR.test(solver)) {
  throw new Error('solver_core.js getFromPrepared() anchor not found');
}
solver = solver.replace(SOLVERS_ANCHOR, () => (
  'let solvers;\n'
  + '    if (input.player_id) {\n'
  + '      solvers = preparedSolverCache.get(input.player_id);\n'
  + '      if (!solvers || input.replace_prepared) {\n'
  + '        solvers = getFromPrepared(preprocessedPlayer);\n'
  + '        preparedSolverCache.set(input.player_id, solvers);\n'
  + '      }\n'
  + '    } else {\n'
  + '      solvers = getFromPrepared(preprocessedPlayer);\n'
  + '    }'
));

if (!solver.includes('preparedSolverCache.set') || !solver.includes('__ypSolverInfo')) {
  throw new Error('solver_core.js cache transform did not apply');
}

const parts = [
  fs.readFileSync(path.join(sourceRoot, 'node_modules/meriyah/dist/meriyah.umd.min.js'), 'utf8'),
  fs.readFileSync(path.join(sourceRoot, 'node_modules/astring/dist/astring.min.js'), 'utf8'),
  // ejs 0.9.0 resolves meriyah/astring through require(); the bundle runs inside
  // an isolated JSVM with no module system, so supply them from the UMD globals.
  // Declared with `var` AFTER the UMDs so they observe an undefined `require`
  // while loading (a hoisted function declaration would make them take the
  // CommonJS branch).
  'var require = function (name) {\n'
    + '  if (name === "meriyah") return globalThis.meriyah;\n'
    + '  if (name === "astring") return globalThis.astring;\n'
    + '  throw new Error("unexpected require(\'" + name + "\')");\n'
    + '};',
  solver,
  // ejs 0.9.0 exports a CommonJS namespace ({ default: main }); older cores
  // exported the function directly. Normalise both.
  'var __ypJsc = typeof jsc === "function" ? jsc : (jsc && jsc.default);\n'
    + 'function __yourpipeEjs(inputJson){return JSON.stringify(__ypJsc(JSON.parse(inputJson)));}\n',
];

const bundle = parts.join('\n');

// C++ raw-string delimiters are limited to 16 characters.
const delimiter = 'YPEJS';
if (bundle.includes(`)${delimiter}"`)) throw new Error('Raw string delimiter collision');

const output = `// Generated mechanically by youtube_core/scripts/build_local_ejs_bundle.mjs.\n`
  + `// Sources: meriyah (ISC), astring (MIT), ejs ${'0.9.0'} solver core (Unlicense).\n`
  + `// EJS core sha3-512: ${EXPECTED_EJS_SHA3_512}\n`
  + `// Regenerate with youtube_core/scripts/build_local_ejs_bundle.mjs <yt-decoder-service/scripts>.\n`
  + `#pragma once\n#include <string_view>\n`
  + `inline constexpr std::string_view YOURPIPE_EJS_BUNDLE = R"${delimiter}(${bundle})${delimiter}";\n`;

const target = path.resolve('youtube_core/src/main/cpp/ejs_bundle.generated.h');
fs.writeFileSync(target, output, 'utf8');
console.log(`${target}: ${bundle.length} JS bytes (ejs core ${solverBytes.length} bytes, sha3-512 verified)`);
