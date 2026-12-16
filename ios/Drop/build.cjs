const path = require('node:path');
const fs = require('node:fs');
const esbuild = require('esbuild');
const modules = path.dirname(path.dirname(path.dirname(require.resolve('@noble/ciphers/aes'))));
const licenses = ['ciphers', 'hashes'].map(name => fs.readFileSync(path.join(modules, '@noble', name, 'LICENSE'), 'utf8'));
esbuild.buildSync({
  entryPoints: [path.join(__dirname, 'client.js')],
  outfile: path.join(__dirname, '../Waslora/drop.js'),
  nodePaths: [modules], bundle: true, target: 'safari16', minify: true,
  banner: {js: '/* @noble/ciphers 1.3.0 and @noble/hashes 1.8.0\n' + licenses.join('\n') + '\n*/'}
});
